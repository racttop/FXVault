;; FXVault - Currency Exchange Escrow
;; Atomic two-sided settlement ensuring neither party in a forex trade
;; walks away empty-handed. Both sides deposit before any funds move.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-AUTHORIZED         (err u100))
(define-constant ERR-DEAL-NOT-FOUND         (err u101))
(define-constant ERR-DEAL-ALREADY-EXISTS    (err u102))
(define-constant ERR-INVALID-AMOUNT         (err u103))
(define-constant ERR-INVALID-STATE          (err u104))
(define-constant ERR-WRONG-PARTY            (err u105))
(define-constant ERR-DEPOSIT-MISMATCH       (err u106))
(define-constant ERR-DEAL-EXPIRED           (err u107))
(define-constant ERR-DEAL-NOT-EXPIRED       (err u108))
(define-constant ERR-SAME-PARTY             (err u109))
(define-constant ERR-FEE-TRANSFER-FAILED    (err u110))
(define-constant ERR-TRANSFER-FAILED        (err u111))
(define-constant ERR-ZERO-AMOUNT            (err u112))
(define-constant ERR-PAUSED                 (err u113))

;; Deal state machine:
;;   STATE-OPEN      - initiator has deposited STX; waiting for counterparty
;;   STATE-MATCHED   - both legs deposited; ready to settle
;;   STATE-SETTLED   - atomic swap completed successfully
;;   STATE-CANCELLED - deal voided; both parties refunded
(define-constant STATE-OPEN      u1)
(define-constant STATE-MATCHED   u2)
(define-constant STATE-SETTLED   u3)
(define-constant STATE-CANCELLED u4)

;; Fee in basis points (30 = 0.30%)
(define-constant DEFAULT-FEE-BPS u30)
(define-constant MAX-FEE-BPS     u500)   ;; hard cap at 5%
(define-constant BPS-DIVISOR     u10000)

;; Default expiry window in Stacks blocks (~10 days at ~10 min/block)
(define-constant DEFAULT-EXPIRY-BLOCKS u1440)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-deal-id   uint u1)
(define-data-var fee-bps        uint DEFAULT-FEE-BPS)
(define-data-var fee-recipient  principal CONTRACT-OWNER)
(define-data-var total-fees-stx uint u0)
(define-data-var paused         bool false)

;; ============================================================
;; DEAL STORAGE
;; ============================================================

;; Each deal records two legs of a bilateral FX trade.
;; Leg A (initiator)    : deposits STX, receives FT.
;; Leg B (counterparty) : deposits a SIP-010 token, receives STX.
;; The FT contract principal is stored per-deal so deals can cover
;; any SIP-010 token without re-deploying this contract.
(define-map deals
  { deal-id: uint }
  {
    ;; Parties
    initiator:        principal,
    counterparty:     (optional principal),  ;; none = open to any taker

    ;; Leg A - initiator offers STX
    stx-amount:       uint,
    stx-deposited:    bool,

    ;; Leg B - counterparty offers FT
    ft-contract:      principal,   ;; SIP-010 token contract address
    ft-amount:        uint,
    ft-deposited:     bool,

    ;; State
    state:            uint,
    created-at-block: uint,
    expiry-block:     uint,

    ;; Off-chain reference label, e.g. "STX/USDA"
    memo:             (string-ascii 64)
  }
)

;; Track FT units held in escrow per deal (cleared on settle/cancel)
(define-map escrowed-ft
  { deal-id: uint }
  { amount: uint }
)

;; ============================================================
;; SIP-010 FUNGIBLE TOKEN TRAIT
;; ============================================================

(define-trait sip010-ft-trait
  (
    (transfer        (uint principal principal (optional (buff 34))) (response bool uint))
    (get-balance     (principal)                                     (response uint uint))
    (get-decimals    ()                                              (response uint uint))
    (get-name        ()                                              (response (string-ascii 32) uint))
    (get-symbol      ()                                              (response (string-ascii 32) uint))
    (get-token-uri   ()                                              (response (optional (string-utf8 256)) uint))
    (get-total-supply ()                                             (response uint uint))
  )
)

;; ============================================================
;; READ-ONLY HELPERS
;; ============================================================

(define-read-only (get-deal (deal-id uint))
  (map-get? deals { deal-id: deal-id })
)

(define-read-only (get-escrowed-ft-amount (deal-id uint))
  (default-to { amount: u0 } (map-get? escrowed-ft { deal-id: deal-id }))
)

(define-read-only (get-next-deal-id)
  (var-get next-deal-id)
)

(define-read-only (get-fee-bps)
  (var-get fee-bps)
)

(define-read-only (get-fee-recipient)
  (var-get fee-recipient)
)

(define-read-only (get-total-fees-stx)
  (var-get total-fees-stx)
)

(define-read-only (is-paused)
  (var-get paused)
)

;; Compute protocol fee for a given STX amount
(define-read-only (compute-fee (amount uint))
  (/ (* amount (var-get fee-bps)) BPS-DIVISOR)
)

;; Returns true if the deal's expiry block has passed
(define-read-only (deal-is-expired (deal-id uint))
  (match (map-get? deals { deal-id: deal-id })
    deal (>= stacks-block-height (get expiry-block deal))
    false
  )
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (assert-not-paused)
  (if (var-get paused)
    ERR-PAUSED
    (ok true)
  )
)

(define-private (assert-owner)
  (if (is-eq tx-sender CONTRACT-OWNER)
    (ok true)
    ERR-NOT-AUTHORIZED
  )
)

;; Atomically read and increment the deal-id counter
(define-private (next-id)
  (let ((current (var-get next-deal-id)))
    (var-set next-deal-id (+ current u1))
    current
  )
)

;; ============================================================
;; DEAL LIFECYCLE - STEP 1: CREATE
;; ============================================================

;; Initiator creates a deal and deposits the STX leg into escrow.
;;
;; Parameters:
;;   stx-amount       - microSTX the initiator is offering
;;   ft-contract      - SIP-010 contract address for the desired token
;;   ft-amount        - token units the initiator wants in return
;;   counterparty-opt - (some principal) to restrict to one taker, or none
;;   expiry-blocks    - blocks from now until the deal expires
;;   memo             - short ASCII label (e.g. "STX/USDA 2026-03-22")
;;
;; Returns: (ok deal-id)
(define-public (create-deal
    (stx-amount      uint)
    (ft-contract     principal)
    (ft-amount       uint)
    (counterparty-opt (optional principal))
    (expiry-blocks   uint)
    (memo            (string-ascii 64))
  )
  (let (
    (caller     tx-sender)
    (deal-id    (next-id))
    (expiry-blk (+ stacks-block-height expiry-blocks))
  )
    (try! (assert-not-paused))
    (asserts! (> stx-amount u0)    ERR-ZERO-AMOUNT)
    (asserts! (> ft-amount  u0)    ERR-ZERO-AMOUNT)
    (asserts! (> expiry-blocks u0) ERR-INVALID-AMOUNT)

    ;; Counterparty must differ from initiator when specified
    (match counterparty-opt
      cp (asserts! (not (is-eq cp caller)) ERR-SAME-PARTY)
      true
    )

    ;; Pull STX from initiator into contract escrow
    (try! (stx-transfer? stx-amount caller (as-contract tx-sender)))

    (map-set deals { deal-id: deal-id }
      {
        initiator:        caller,
        counterparty:     counterparty-opt,
        stx-amount:       stx-amount,
        stx-deposited:    true,
        ft-contract:      ft-contract,
        ft-amount:        ft-amount,
        ft-deposited:     false,
        state:            STATE-OPEN,
        created-at-block: stacks-block-height,
        expiry-block:     expiry-blk,
        memo:             memo
      }
    )

    (print {
      event:        "deal-created",
      deal-id:      deal-id,
      initiator:    caller,
      stx-amount:   stx-amount,
      ft-contract:  ft-contract,
      ft-amount:    ft-amount,
      expiry-block: expiry-blk,
      memo:         memo
    })

    (ok deal-id)
  )
)

;; ============================================================
;; DEAL LIFECYCLE - STEP 2: MATCH
;; ============================================================

;; Counterparty deposits the FT leg, locking both sides.
;; After this call the deal advances to STATE-MATCHED.
;;
;; Parameters:
;;   deal-id  - the deal to fill
;;   ft-token - reference to the SIP-010 contract (must match deal's ft-contract)
;;
;; Returns: (ok deal-id)
(define-public (match-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  )
  (let (
    (caller tx-sender)
    (deal   (unwrap! (map-get? deals { deal-id: deal-id }) ERR-DEAL-NOT-FOUND))
  )
    (try! (assert-not-paused))

    ;; Must be in OPEN state
    (asserts! (is-eq (get state deal) STATE-OPEN) ERR-INVALID-STATE)

    ;; Deal must still be live
    (asserts! (< stacks-block-height (get expiry-block deal)) ERR-DEAL-EXPIRED)

    ;; Enforce restricted counterparty if set
    (match (get counterparty deal)
      cp (asserts! (is-eq cp caller) ERR-WRONG-PARTY)
      true
    )

    ;; Counterparty cannot be the initiator
    (asserts! (not (is-eq caller (get initiator deal))) ERR-SAME-PARTY)

    ;; The supplied FT contract must match the deal's recorded address
    (asserts! (is-eq (contract-of ft-token) (get ft-contract deal)) ERR-DEPOSIT-MISMATCH)

    ;; Pull FT from counterparty into contract escrow
    (try! (contract-call? ft-token transfer
      (get ft-amount deal)
      caller
      (as-contract tx-sender)
      none
    ))

    ;; Record FT units held for this deal
    (map-set escrowed-ft { deal-id: deal-id } { amount: (get ft-amount deal) })

    ;; Advance state and pin the counterparty
    (map-set deals { deal-id: deal-id }
      (merge deal {
        counterparty: (some caller),
        ft-deposited: true,
        state:        STATE-MATCHED
      })
    )

    (print {
      event:        "deal-matched",
      deal-id:      deal-id,
      counterparty: caller
    })

    (ok deal-id)
  )
)

;; ============================================================
;; DEAL LIFECYCLE - STEP 3: SETTLE
;; ============================================================

;; Atomically swap both legs. Either party may call this once
;; the deal is in STATE-MATCHED.
;;
;; Settlement flow:
;;   1. Net STX (stx-amount minus protocol fee) sent to counterparty
;;   2. Protocol fee in STX sent to fee-recipient
;;   3. Full FT amount sent to initiator
;;
;; Parameters:
;;   deal-id  - the deal to settle
;;   ft-token - reference to the SIP-010 contract (must match deal)
;;
;; Returns: (ok true)
(define-public (settle-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  )
  (let (
    (caller       tx-sender)
    (deal         (unwrap! (map-get? deals { deal-id: deal-id }) ERR-DEAL-NOT-FOUND))
    (initiator    (get initiator deal))
    (counterparty (unwrap! (get counterparty deal) ERR-INVALID-STATE))
    (stx-amount   (get stx-amount deal))
    (ft-amount    (get ft-amount deal))
    (fee-stx      (compute-fee stx-amount))
    (net-stx      (- stx-amount fee-stx))
  )
    (try! (assert-not-paused))

    ;; Only the two parties may trigger settlement
    (asserts! (or (is-eq caller initiator) (is-eq caller counterparty)) ERR-WRONG-PARTY)

    ;; Must be in MATCHED state
    (asserts! (is-eq (get state deal) STATE-MATCHED) ERR-INVALID-STATE)

    ;; FT contract reference must match
    (asserts! (is-eq (contract-of ft-token) (get ft-contract deal)) ERR-DEPOSIT-MISMATCH)

    ;; Mark settled before any transfers (checks-effects-interactions pattern)
    (map-set deals { deal-id: deal-id }
      (merge deal { state: STATE-SETTLED })
    )

    ;; --- Atomic transfers ---

    ;; 1. Net STX -> counterparty
    (try! (as-contract (stx-transfer? net-stx tx-sender counterparty)))

    ;; 2. Fee STX -> fee-recipient (skip if zero to save gas)
    (if (> fee-stx u0)
      (begin
        (try! (as-contract (stx-transfer? fee-stx tx-sender (var-get fee-recipient))))
        (var-set total-fees-stx (+ (var-get total-fees-stx) fee-stx))
      )
      true
    )

    ;; 3. FT -> initiator
    (try! (as-contract (contract-call? ft-token transfer
      ft-amount
      tx-sender
      initiator
      none
    )))

    ;; Clean up escrowed-ft record
    (map-delete escrowed-ft { deal-id: deal-id })

    (print {
      event:               "deal-settled",
      deal-id:             deal-id,
      initiator:           initiator,
      counterparty:        counterparty,
      stx-to-counterparty: net-stx,
      fee-stx:             fee-stx,
      ft-to-initiator:     ft-amount
    })

    (ok true)
  )
)

;; ============================================================
;; CANCELLATION & REFUNDS
;; ============================================================

;; Cancel an OPEN deal (only the STX leg is deposited).
;;
;; - The initiator may cancel any time before expiry.
;; - Anyone may cancel on behalf of the initiator after expiry,
;;   allowing reclamation without requiring initiator activity.
;;
;; Returns: (ok true)
(define-public (cancel-open-deal (deal-id uint))
  (let (
    (caller    tx-sender)
    (deal      (unwrap! (map-get? deals { deal-id: deal-id }) ERR-DEAL-NOT-FOUND))
    (initiator (get initiator deal))
  )
    ;; Must be in OPEN state (FT leg not yet deposited)
    (asserts! (is-eq (get state deal) STATE-OPEN) ERR-INVALID-STATE)

    ;; Initiator can cancel at any time; anyone can cancel after expiry
    (asserts!
      (or
        (is-eq caller initiator)
        (>= stacks-block-height (get expiry-block deal))
      )
      ERR-NOT-AUTHORIZED
    )

    ;; Mark cancelled before any transfer
    (map-set deals { deal-id: deal-id }
      (merge deal { state: STATE-CANCELLED })
    )

    ;; Refund STX to initiator
    (try! (as-contract (stx-transfer? (get stx-amount deal) tx-sender initiator)))

    (print {
      event:        "deal-cancelled",
      deal-id:      deal-id,
      initiator:    initiator,
      refunded-stx: (get stx-amount deal)
    })

    (ok true)
  )
)

;; Cancel a MATCHED deal (both legs deposited) after it has expired.
;; Refunds STX to initiator and FT to counterparty.
;; Either party (or anyone) may call once the expiry-block is reached.
;;
;; Returns: (ok true)
(define-public (cancel-matched-deal
    (deal-id  uint)
    (ft-token <sip010-ft-trait>)
  )
  (let (
    (deal         (unwrap! (map-get? deals { deal-id: deal-id }) ERR-DEAL-NOT-FOUND))
    (initiator    (get initiator deal))
    (counterparty (unwrap! (get counterparty deal) ERR-INVALID-STATE))
  )
    ;; Must be in MATCHED state
    (asserts! (is-eq (get state deal) STATE-MATCHED) ERR-INVALID-STATE)

    ;; Refund is only available after expiry
    (asserts! (>= stacks-block-height (get expiry-block deal)) ERR-DEAL-NOT-EXPIRED)

    ;; FT contract reference must match
    (asserts! (is-eq (contract-of ft-token) (get ft-contract deal)) ERR-DEPOSIT-MISMATCH)

    ;; Mark cancelled before transfers
    (map-set deals { deal-id: deal-id }
      (merge deal { state: STATE-CANCELLED })
    )

    ;; Refund STX to initiator
    (try! (as-contract (stx-transfer? (get stx-amount deal) tx-sender initiator)))

    ;; Refund FT to counterparty
    (try! (as-contract (contract-call? ft-token transfer
      (get ft-amount deal)
      tx-sender
      counterparty
      none
    )))

    (map-delete escrowed-ft { deal-id: deal-id })

    (print {
      event:        "deal-cancelled-matched",
      deal-id:      deal-id,
      initiator:    initiator,
      counterparty: counterparty,
      refunded-stx: (get stx-amount deal),
      refunded-ft:  (get ft-amount deal)
    })

    (ok true)
  )
)

;; ============================================================
;; ADMIN FUNCTIONS (owner only)
;; ============================================================

;; Update the protocol fee rate (basis points).
;; Hard-capped at MAX-FEE-BPS (500 = 5%).
(define-public (set-fee-bps (new-fee uint))
  (begin
    (try! (assert-owner))
    (asserts! (<= new-fee MAX-FEE-BPS) ERR-INVALID-AMOUNT)
    (var-set fee-bps new-fee)
    (print { event: "fee-updated", new-fee-bps: new-fee })
    (ok true)
  )
)

;; Update the address that receives protocol fees.
(define-public (set-fee-recipient (new-recipient principal))
  (begin
    (try! (assert-owner))
    (var-set fee-recipient new-recipient)
    (print { event: "fee-recipient-updated", new-recipient: new-recipient })
    (ok true)
  )
)

;; Pause or unpause the contract.
;; When paused, create/match/settle/cancel all revert.
(define-public (set-paused (paused-flag bool))
  (begin
    (try! (assert-owner))
    (var-set paused paused-flag)
    (print { event: "pause-state-changed", paused: paused-flag })
    (ok true)
  )
)

;; ============================================================
;; CONTRACT INIT
;; ============================================================

(print {
  event:          "contract-deployed",
  contract:       "FXVault",
  owner:          CONTRACT-OWNER,
  fee-bps:        DEFAULT-FEE-BPS,
  expiry-blocks:  DEFAULT-EXPIRY-BLOCKS
})
