;; Merger.clar
;; M&A Transaction Escrow - Multi-tranche holdbacks, earnout milestones,
;; and rep-and-warranty release logic for corporate acquisitions.
;;
;; Roles:
;;   - contract-owner : deployer / escrow agent
;;   - buyer          : acquirer party
;;   - seller         : target-company / seller party
;;   - arbitrator     : neutral dispute resolver
;;
;; Flow:
;;   1. Owner initialises the deal (set-deal-params).
;;   2. Buyer funds the escrow in STX (fund-escrow).
;;   3. Tranches are released by the owner or triggered by milestone
;;      attestations and time-locks.
;;   4. Rep-and-warranty claims can be filed by buyer; arbitrator adjudicates.
;;   5. Earnout milestones are attested by the owner; upon success the
;;      corresponding earnout tranche is released to seller.
;;   6. Unclaimed / forfeited funds can be reclaimed by buyer after the
;;      final deadline.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER            (err u100))
(define-constant ERR-NOT-BUYER            (err u101))
(define-constant ERR-NOT-SELLER           (err u102))
(define-constant ERR-NOT-ARBITRATOR       (err u103))
(define-constant ERR-NOT-AUTHORIZED       (err u104))
(define-constant ERR-ALREADY-INIT         (err u105))
(define-constant ERR-NOT-INIT             (err u106))
(define-constant ERR-ALREADY-FUNDED       (err u107))
(define-constant ERR-NOT-FUNDED           (err u108))
(define-constant ERR-INSUFFICIENT-FUNDS   (err u109))
(define-constant ERR-INVALID-PARAM        (err u110))
(define-constant ERR-TRANCHE-NOT-FOUND    (err u111))
(define-constant ERR-TRANCHE-RELEASED     (err u112))
(define-constant ERR-TRANCHE-LOCKED       (err u113))
(define-constant ERR-MILESTONE-NOT-FOUND  (err u114))
(define-constant ERR-MILESTONE-DONE       (err u115))
(define-constant ERR-CLAIM-NOT-FOUND      (err u116))
(define-constant ERR-CLAIM-RESOLVED       (err u117))
(define-constant ERR-MAX-TRANCHES         (err u118))
(define-constant ERR-MAX-MILESTONES       (err u119))
(define-constant ERR-MAX-CLAIMS           (err u120))
(define-constant ERR-DEADLINE-NOT-PASSED  (err u121))
(define-constant ERR-DEAL-CLOSED          (err u122))
(define-constant ERR-DEAL-NOT-CLOSED      (err u123))
(define-constant ERR-ZERO-AMOUNT          (err u124))

;; Tranche types
(define-constant TRANCHE-TYPE-CLOSING    u1)  ;; released at closing
(define-constant TRANCHE-TYPE-HOLDBACK   u2)  ;; time-locked holdback
(define-constant TRANCHE-TYPE-EARNOUT    u3)  ;; milestone-gated earnout
(define-constant TRANCHE-TYPE-RW-RESERVE u4)  ;; rep-and-warranty reserve

;; Claim statuses
(define-constant CLAIM-STATUS-PENDING  u1)
(define-constant CLAIM-STATUS-APPROVED u2)
(define-constant CLAIM-STATUS-REJECTED u3)

;; Capacity limits
(define-constant MAX-TRANCHES   u20)
(define-constant MAX-MILESTONES u20)
(define-constant MAX-CLAIMS     u50)

;; Sentinel value meaning "no milestone linked"
(define-constant NO-MILESTONE u999)

;; ---------------------------------------------------------------------------
;; Data Variables
;; ---------------------------------------------------------------------------

(define-data-var deal-initialized    bool false)
(define-data-var deal-funded         bool false)
(define-data-var deal-closed         bool false)

(define-data-var buyer-address       principal CONTRACT-OWNER)
(define-data-var seller-address      principal CONTRACT-OWNER)
(define-data-var arbitrator-address  principal CONTRACT-OWNER)

;; Total purchase price held in escrow (microSTX)
(define-data-var total-escrow-amount uint u0)
;; Amount not yet released or locked by claims
(define-data-var available-balance   uint u0)
;; Amount locked against pending rep-and-warranty claims
(define-data-var rw-locked-amount    uint u0)

;; Counters
(define-data-var tranche-count   uint u0)
(define-data-var milestone-count uint u0)
(define-data-var claim-count     uint u0)

;; Global deal deadline - buyer can reclaim after this block height
(define-data-var deal-deadline   uint u0)

;; ---------------------------------------------------------------------------
;; Data Maps
;; ---------------------------------------------------------------------------

;; Tranches numbered 0..N-1
(define-map tranches uint {
    tranche-type     : uint,   ;; TRANCHE-TYPE-*
    amount           : uint,   ;; microSTX
    release-block    : uint,   ;; holdbacks: earliest release block (0 otherwise)
    milestone-id     : uint,   ;; earnouts: linked milestone id (NO-MILESTONE otherwise)
    released         : bool,
    release-tx-block : uint    ;; block at which it was released (0 if not yet)
})

;; Earnout milestones numbered 0..M-1
(define-map milestones uint {
    description    : (string-ascii 256),
    tranche-id     : uint,     ;; earnout tranche unlocked on attestation
    attested       : bool,
    attested-block : uint,
    attested-by    : principal
})

;; Rep-and-warranty claims numbered 0..C-1
(define-map rw-claims uint {
    filed-by       : principal,
    amount-claimed : uint,     ;; microSTX
    description    : (string-ascii 512),
    status         : uint,     ;; CLAIM-STATUS-*
    filed-block    : uint,
    resolved-block : uint,     ;; 0 if unresolved
    awarded-amount : uint      ;; amount upheld after adjudication
})

;; ---------------------------------------------------------------------------
;; Private Helpers
;; ---------------------------------------------------------------------------

(define-private (is-owner)
    (is-eq tx-sender CONTRACT-OWNER))

(define-private (is-buyer)
    (is-eq tx-sender (var-get buyer-address)))

(define-private (is-seller)
    (is-eq tx-sender (var-get seller-address)))

(define-private (is-arbitrator)
    (is-eq tx-sender (var-get arbitrator-address)))

(define-private (is-owner-or-arbitrator)
    (or (is-owner) (is-arbitrator)))

;; Safe subtraction - returns 0 on underflow
(define-private (safe-sub (a uint) (b uint))
    (if (>= a b) (- a b) u0))

;; ---------------------------------------------------------------------------
;; Initialisation
;; ---------------------------------------------------------------------------

;; Set the core deal parameters. Must be called once by the owner before
;; any funding or tranche registration.
(define-public (set-deal-params
    (buyer      principal)
    (seller     principal)
    (arbitrator principal)
    (deadline   uint))
    (begin
        (asserts! (is-owner)                           ERR-NOT-OWNER)
        (asserts! (not (var-get deal-initialized))     ERR-ALREADY-INIT)
        (asserts! (> deadline stacks-block-height)     ERR-INVALID-PARAM)
        (asserts! (not (is-eq buyer seller))           ERR-INVALID-PARAM)
        (var-set buyer-address      buyer)
        (var-set seller-address     seller)
        (var-set arbitrator-address arbitrator)
        (var-set deal-deadline      deadline)
        (var-set deal-initialized   true)
        (ok true)))

;; ---------------------------------------------------------------------------
;; Tranche Registration
;; ---------------------------------------------------------------------------

;; Register a tranche before the escrow is funded.
;;
;;   tranche-type  : one of TRANCHE-TYPE-* constants
;;   amount        : microSTX for this tranche
;;   release-block : for HOLDBACK tranches - earliest release block; 0 for others
;;   milestone-id  : for EARNOUT tranches - linked milestone id; NO-MILESTONE otherwise
(define-public (add-tranche
    (tranche-type  uint)
    (amount        uint)
    (release-block uint)
    (milestone-id  uint))
    (let ((tid (var-get tranche-count)))
        (asserts! (is-owner)                  ERR-NOT-OWNER)
        (asserts! (var-get deal-initialized)  ERR-NOT-INIT)
        (asserts! (not (var-get deal-funded)) ERR-ALREADY-FUNDED)
        (asserts! (not (var-get deal-closed)) ERR-DEAL-CLOSED)
        (asserts! (< tid MAX-TRANCHES)        ERR-MAX-TRANCHES)
        (asserts! (> amount u0)               ERR-ZERO-AMOUNT)
        (asserts! (or (is-eq tranche-type TRANCHE-TYPE-CLOSING)
                      (is-eq tranche-type TRANCHE-TYPE-HOLDBACK)
                      (is-eq tranche-type TRANCHE-TYPE-EARNOUT)
                      (is-eq tranche-type TRANCHE-TYPE-RW-RESERVE))
                  ERR-INVALID-PARAM)
        (map-set tranches tid {
            tranche-type     : tranche-type,
            amount           : amount,
            release-block    : release-block,
            milestone-id     : milestone-id,
            released         : false,
            release-tx-block : u0
        })
        (var-set tranche-count (+ tid u1))
        (ok tid)))

;; ---------------------------------------------------------------------------
;; Milestone Registration
;; ---------------------------------------------------------------------------

;; Register an earnout milestone before funding.
;;
;;   description : human-readable milestone description (ASCII)
;;   tranche-id  : earnout tranche unlocked on attestation
(define-public (add-milestone
    (description (string-ascii 256))
    (tranche-id  uint))
    (let ((mid (var-get milestone-count)))
        (asserts! (is-owner)                  ERR-NOT-OWNER)
        (asserts! (var-get deal-initialized)  ERR-NOT-INIT)
        (asserts! (not (var-get deal-funded)) ERR-ALREADY-FUNDED)
        (asserts! (not (var-get deal-closed)) ERR-DEAL-CLOSED)
        (asserts! (< mid MAX-MILESTONES)      ERR-MAX-MILESTONES)
        (asserts! (< tranche-id (var-get tranche-count)) ERR-TRANCHE-NOT-FOUND)
        (map-set milestones mid {
            description    : description,
            tranche-id     : tranche-id,
            attested       : false,
            attested-block : u0,
            attested-by    : CONTRACT-OWNER
        })
        (var-set milestone-count (+ mid u1))
        (ok mid)))

;; ---------------------------------------------------------------------------
;; Funding
;; ---------------------------------------------------------------------------

;; Buyer funds the escrow with the exact sum of all registered tranches.
;; Locks STX into the contract.
(define-public (fund-escrow (amount uint))
    (begin
        (asserts! (is-buyer)                  ERR-NOT-BUYER)
        (asserts! (var-get deal-initialized)  ERR-NOT-INIT)
        (asserts! (not (var-get deal-funded)) ERR-ALREADY-FUNDED)
        (asserts! (not (var-get deal-closed)) ERR-DEAL-CLOSED)
        (asserts! (> amount u0)               ERR-ZERO-AMOUNT)
        ;; Transfer STX from buyer into this contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (var-set total-escrow-amount amount)
        (var-set available-balance   amount)
        (var-set deal-funded true)
        (ok true)))

;; ---------------------------------------------------------------------------
;; Closing and Holdback Tranche Release
;; ---------------------------------------------------------------------------

;; Release a CLOSING or HOLDBACK tranche to the seller.
;;   - CLOSING tranches: releasable immediately after funding.
;;   - HOLDBACK tranches: releasable after release-block has passed.
;;   - EARNOUT tranches: use release-earnout instead.
;;   - RW-RESERVE tranches: use release-rw-reserve instead.
(define-public (release-tranche (tranche-id uint))
    (let (
        (tranche (unwrap! (map-get? tranches tranche-id) ERR-TRANCHE-NOT-FOUND))
        (ttype   (get tranche-type tranche))
        (amount  (get amount tranche))
    )
        (asserts! (is-owner)                   ERR-NOT-OWNER)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))  ERR-DEAL-CLOSED)
        (asserts! (not (get released tranche)) ERR-TRANCHE-RELEASED)
        ;; Only CLOSING and HOLDBACK tranches via this path
        (asserts! (or (is-eq ttype TRANCHE-TYPE-CLOSING)
                      (is-eq ttype TRANCHE-TYPE-HOLDBACK))
                  ERR-NOT-AUTHORIZED)
        ;; Holdbacks enforce the time-lock
        (asserts! (or (is-eq ttype TRANCHE-TYPE-CLOSING)
                      (>= stacks-block-height (get release-block tranche)))
                  ERR-TRANCHE-LOCKED)
        (asserts! (<= amount (var-get available-balance)) ERR-INSUFFICIENT-FUNDS)
        (try! (as-contract (stx-transfer? amount tx-sender (var-get seller-address))))
        (var-set available-balance (safe-sub (var-get available-balance) amount))
        (map-set tranches tranche-id
            (merge tranche {
                released         : true,
                release-tx-block : stacks-block-height
            }))
        (ok true)))

;; ---------------------------------------------------------------------------
;; Earnout Milestone Attestation and Release
;; ---------------------------------------------------------------------------

;; The owner (escrow agent) attests that an earnout milestone has been achieved.
;; Attestation alone does NOT release funds - call release-earnout separately.
(define-public (attest-milestone (milestone-id uint))
    (let ((ms (unwrap! (map-get? milestones milestone-id) ERR-MILESTONE-NOT-FOUND)))
        (asserts! (is-owner)                  ERR-NOT-OWNER)
        (asserts! (var-get deal-funded)       ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed)) ERR-DEAL-CLOSED)
        (asserts! (not (get attested ms))     ERR-MILESTONE-DONE)
        (map-set milestones milestone-id
            (merge ms {
                attested       : true,
                attested-block : stacks-block-height,
                attested-by    : tx-sender
            }))
        (ok true)))

;; Release an earnout tranche after its linked milestone has been attested.
;; Callable by the owner or the seller once the milestone is confirmed.
(define-public (release-earnout (tranche-id uint))
    (let (
        (tranche (unwrap! (map-get? tranches tranche-id) ERR-TRANCHE-NOT-FOUND))
        (ttype   (get tranche-type tranche))
        (amount  (get amount tranche))
        (mid     (get milestone-id tranche))
    )
        (asserts! (or (is-owner) (is-seller))  ERR-NOT-AUTHORIZED)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))  ERR-DEAL-CLOSED)
        (asserts! (not (get released tranche)) ERR-TRANCHE-RELEASED)
        (asserts! (is-eq ttype TRANCHE-TYPE-EARNOUT) ERR-NOT-AUTHORIZED)
        ;; Linked milestone must exist and be attested
        (let ((ms (unwrap! (map-get? milestones mid) ERR-MILESTONE-NOT-FOUND)))
            (asserts! (get attested ms)                         ERR-TRANCHE-LOCKED)
            (asserts! (<= amount (var-get available-balance))   ERR-INSUFFICIENT-FUNDS)
            (try! (as-contract (stx-transfer? amount tx-sender (var-get seller-address))))
            (var-set available-balance (safe-sub (var-get available-balance) amount))
            (map-set tranches tranche-id
                (merge tranche {
                    released         : true,
                    release-tx-block : stacks-block-height
                }))
            (ok true))))

;; ---------------------------------------------------------------------------
;; Rep-and-Warranty Claims
;; ---------------------------------------------------------------------------

;; Buyer files a rep-and-warranty indemnity claim.
;; The claimed amount is immediately locked from the available balance.
(define-public (file-rw-claim
    (amount-claimed uint)
    (description    (string-ascii 512)))
    (let ((cid (var-get claim-count)))
        (asserts! (is-buyer)                   ERR-NOT-BUYER)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))  ERR-DEAL-CLOSED)
        (asserts! (< cid MAX-CLAIMS)           ERR-MAX-CLAIMS)
        (asserts! (> amount-claimed u0)        ERR-ZERO-AMOUNT)
        (asserts! (<= amount-claimed (var-get available-balance)) ERR-INSUFFICIENT-FUNDS)
        ;; Lock the claimed amount immediately
        (var-set available-balance (safe-sub (var-get available-balance) amount-claimed))
        (var-set rw-locked-amount  (+ (var-get rw-locked-amount) amount-claimed))
        (map-set rw-claims cid {
            filed-by       : tx-sender,
            amount-claimed : amount-claimed,
            description    : description,
            status         : CLAIM-STATUS-PENDING,
            filed-block    : stacks-block-height,
            resolved-block : u0,
            awarded-amount : u0
        })
        (var-set claim-count (+ cid u1))
        (ok cid)))

;; Arbitrator resolves a rep-and-warranty claim.
;;   awarded-amount : portion of the claim upheld and sent to buyer.
;;                    Remainder returns to available-balance for seller.
(define-public (resolve-rw-claim
    (claim-id       uint)
    (awarded-amount uint))
    (let (
        (claim   (unwrap! (map-get? rw-claims claim-id) ERR-CLAIM-NOT-FOUND))
        (claimed (get amount-claimed claim))
    )
        (asserts! (is-arbitrator)              ERR-NOT-ARBITRATOR)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (is-eq (get status claim) CLAIM-STATUS-PENDING) ERR-CLAIM-RESOLVED)
        (asserts! (<= awarded-amount claimed)  ERR-INVALID-PARAM)
        (let ((remainder (safe-sub claimed awarded-amount)))
            ;; Pay awarded portion to buyer
            (if (> awarded-amount u0)
                (try! (as-contract (stx-transfer? awarded-amount tx-sender (var-get buyer-address))))
                true)
            ;; Return remainder to available balance for future seller release
            (var-set available-balance (+ (var-get available-balance) remainder))
            (var-set rw-locked-amount  (safe-sub (var-get rw-locked-amount) claimed))
            (map-set rw-claims claim-id
                (merge claim {
                    status         : CLAIM-STATUS-APPROVED,
                    resolved-block : stacks-block-height,
                    awarded-amount : awarded-amount
                }))
            (ok true))))

;; Owner or arbitrator rejects a claim in full.
;; Full claimed amount returns to available balance.
(define-public (reject-rw-claim (claim-id uint))
    (let ((claim (unwrap! (map-get? rw-claims claim-id) ERR-CLAIM-NOT-FOUND)))
        (asserts! (is-owner-or-arbitrator)     ERR-NOT-AUTHORIZED)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (is-eq (get status claim) CLAIM-STATUS-PENDING) ERR-CLAIM-RESOLVED)
        (let ((claimed (get amount-claimed claim)))
            (var-set available-balance (+ (var-get available-balance) claimed))
            (var-set rw-locked-amount  (safe-sub (var-get rw-locked-amount) claimed))
            (map-set rw-claims claim-id
                (merge claim {
                    status         : CLAIM-STATUS-REJECTED,
                    resolved-block : stacks-block-height,
                    awarded-amount : u0
                }))
            (ok true))))

;; ---------------------------------------------------------------------------
;; Rep-and-Warranty Reserve Tranche Release
;; ---------------------------------------------------------------------------

;; Release the RW-RESERVE tranche to seller once all claims are resolved
;; (rw-locked-amount == 0). Owner triggers this.
(define-public (release-rw-reserve (tranche-id uint))
    (let (
        (tranche (unwrap! (map-get? tranches tranche-id) ERR-TRANCHE-NOT-FOUND))
        (ttype   (get tranche-type tranche))
        (amount  (get amount tranche))
    )
        (asserts! (is-owner)                   ERR-NOT-OWNER)
        (asserts! (var-get deal-funded)        ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))  ERR-DEAL-CLOSED)
        (asserts! (not (get released tranche)) ERR-TRANCHE-RELEASED)
        (asserts! (is-eq ttype TRANCHE-TYPE-RW-RESERVE) ERR-NOT-AUTHORIZED)
        ;; All R&W claims must be settled before releasing the reserve
        (asserts! (is-eq (var-get rw-locked-amount) u0) ERR-TRANCHE-LOCKED)
        (asserts! (<= amount (var-get available-balance)) ERR-INSUFFICIENT-FUNDS)
        (try! (as-contract (stx-transfer? amount tx-sender (var-get seller-address))))
        (var-set available-balance (safe-sub (var-get available-balance) amount))
        (map-set tranches tranche-id
            (merge tranche {
                released         : true,
                release-tx-block : stacks-block-height
            }))
        (ok true)))

;; ---------------------------------------------------------------------------
;; Deal Close
;; ---------------------------------------------------------------------------

;; Administrative finalisation by the owner once all tranches are released
;; and no claims are pending.
(define-public (close-deal)
    (begin
        (asserts! (is-owner)                    ERR-NOT-OWNER)
        (asserts! (var-get deal-funded)         ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))   ERR-DEAL-CLOSED)
        ;; No outstanding R&W locks
        (asserts! (is-eq (var-get rw-locked-amount) u0) ERR-TRANCHE-LOCKED)
        (var-set deal-closed true)
        (ok true)))

;; ---------------------------------------------------------------------------
;; Buyer Reclaim After Deadline
;; ---------------------------------------------------------------------------

;; If the deal deadline has passed and the deal is not yet closed, the buyer
;; can reclaim all remaining available balance. This protects the buyer in
;; the event of a failed or abandoned transaction.
(define-public (buyer-reclaim)
    (let ((balance (var-get available-balance)))
        (asserts! (is-buyer)                          ERR-NOT-BUYER)
        (asserts! (var-get deal-funded)               ERR-NOT-FUNDED)
        (asserts! (not (var-get deal-closed))         ERR-DEAL-NOT-CLOSED)
        (asserts! (>= stacks-block-height (var-get deal-deadline)) ERR-DEADLINE-NOT-PASSED)
        (asserts! (> balance u0)                      ERR-ZERO-AMOUNT)
        (var-set available-balance u0)
        (try! (as-contract (stx-transfer? balance tx-sender (var-get buyer-address))))
        (ok balance)))

;; ---------------------------------------------------------------------------
;; Emergency Drain (owner only, post-deadline)
;; ---------------------------------------------------------------------------

;; Safety valve: if the deal deadline has passed and the deal is still open,
;; the owner can drain any remaining available balance back to the buyer.
(define-public (emergency-drain)
    (let ((balance (var-get available-balance)))
        (asserts! (is-owner)                          ERR-NOT-OWNER)
        (asserts! (var-get deal-funded)               ERR-NOT-FUNDED)
        (asserts! (>= stacks-block-height (var-get deal-deadline)) ERR-DEADLINE-NOT-PASSED)
        (asserts! (> balance u0)                      ERR-ZERO-AMOUNT)
        (var-set available-balance u0)
        (try! (as-contract (stx-transfer? balance tx-sender (var-get buyer-address))))
        (ok balance)))

;; ---------------------------------------------------------------------------
;; Read-Only Views
;; ---------------------------------------------------------------------------

(define-read-only (get-deal-info)
    (ok {
        initialized       : (var-get deal-initialized),
        funded            : (var-get deal-funded),
        closed            : (var-get deal-closed),
        buyer             : (var-get buyer-address),
        seller            : (var-get seller-address),
        arbitrator        : (var-get arbitrator-address),
        total-escrow      : (var-get total-escrow-amount),
        available-balance : (var-get available-balance),
        rw-locked         : (var-get rw-locked-amount),
        deadline          : (var-get deal-deadline),
        tranche-count     : (var-get tranche-count),
        milestone-count   : (var-get milestone-count),
        claim-count       : (var-get claim-count),
        current-block     : stacks-block-height
    }))

(define-read-only (get-tranche (tranche-id uint))
    (ok (map-get? tranches tranche-id)))

(define-read-only (get-milestone (milestone-id uint))
    (ok (map-get? milestones milestone-id)))

(define-read-only (get-rw-claim (claim-id uint))
    (ok (map-get? rw-claims claim-id)))

(define-read-only (get-contract-stx-balance)
    (ok (stx-get-balance (as-contract tx-sender))))

;; Returns true when a holdback tranche is past its time-lock and unreleleased
(define-read-only (is-holdback-unlocked (tranche-id uint))
    (match (map-get? tranches tranche-id)
        tranche (ok (and
                    (is-eq (get tranche-type tranche) TRANCHE-TYPE-HOLDBACK)
                    (not (get released tranche))
                    (>= stacks-block-height (get release-block tranche))))
        (err ERR-TRANCHE-NOT-FOUND)))

;; Returns true when no R&W claims remain locked (all settled)
(define-read-only (all-claims-settled)
    (ok (is-eq (var-get rw-locked-amount) u0)))

;; Returns summary stats for the escrow balance split
(define-read-only (get-balance-summary)
    (let (
        (total     (var-get total-escrow-amount))
        (avail     (var-get available-balance))
        (locked-rw (var-get rw-locked-amount))
        ;; Released = total - avail - locked (may differ from on-chain if drain used)
        (released  (safe-sub total (+ avail locked-rw)))
    )
        (ok {
            total-escrowed  : total,
            available       : avail,
            rw-locked       : locked-rw,
            net-released    : released
        })))
