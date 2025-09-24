;; SeniorDAO - Senior Care Fund Contract
;; A smart contract for managing elderly care funding through community contributions

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u401))
(define-constant ERR_INSUFFICIENT_FUNDS (err u402))
(define-constant ERR_INVALID_AMOUNT (err u403))
(define-constant ERR_MEMBER_NOT_FOUND (err u404))
(define-constant ERR_REQUEST_NOT_FOUND (err u405))
(define-constant ERR_REQUEST_NOT_APPROVED (err u406))
(define-constant MIN_CONTRIBUTION u100000) ;; 0.1 STX minimum contribution
(define-constant MAX_FUND_REQUEST u10000000) ;; 10 STX maximum request

;; Data Variables
(define-data-var total-fund-balance uint u0)
(define-data-var next-request-id uint u1)
(define-data-var total-members uint u0)
(define-data-var emergency-pause bool false)

;; Data Maps
(define-map member-contributions principal uint)
(define-map member-join-block principal uint)
(define-map care-requests
    uint
    {
        requester: principal,
        amount: uint,
        description: (string-utf8 256),
        approved: bool,
        executed: bool,
        created-at: uint,
        approver: (optional principal)
    }
)
(define-map member-reputation principal uint)
(define-map total-care-received principal uint)

;; Read-only functions
(define-read-only (get-fund-balance)
    (var-get total-fund-balance)
)

(define-read-only (get-member-contribution (member principal))
    (default-to u0 (map-get? member-contributions member))
)

(define-read-only (get-member-reputation (member principal))
    (default-to u0 (map-get? member-reputation member))
)

(define-read-only (get-care-request (request-id uint))
    (map-get? care-requests request-id)
)

(define-read-only (get-total-members)
    (var-get total-members)
)

(define-read-only (get-next-request-id)
    (var-get next-request-id)
)

(define-read-only (is-member (account principal))
    (> (get-member-contribution account) u0)
)

(define-read-only (get-total-care-received (member principal))
    (default-to u0 (map-get? total-care-received member))
)

(define-read-only (is-emergency-paused)
    (var-get emergency-pause)
)

(define-read-only (calculate-voting-weight (member principal))
    (let
        (
            (contribution (get-member-contribution member))
            (reputation (get-member-reputation member))
            (join-block (default-to stacks-block-height (map-get? member-join-block member)))
            (membership-duration (- stacks-block-height join-block))
        )
        (+ contribution reputation membership-duration)
    )
)

;; Public functions
(define-public (contribute-to-fund (amount uint))
    (let
        (
            (current-contribution (get-member-contribution tx-sender))
            (new-contribution (+ current-contribution amount))
        )
        (asserts! (not (var-get emergency-pause)) (err u500))
        (asserts! (>= amount MIN_CONTRIBUTION) ERR_INVALID_AMOUNT)
        
        ;; Transfer STX to contract
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Update member contribution
        (map-set member-contributions tx-sender new-contribution)
        
        ;; Set join block if first contribution
        (if (is-eq current-contribution u0)
            (begin
                (map-set member-join-block tx-sender stacks-block-height)
                (var-set total-members (+ (var-get total-members) u1))
            )
            true
        )
        
        ;; Update total fund balance
        (var-set total-fund-balance (+ (var-get total-fund-balance) amount))
        
        ;; Increase reputation for contribution
        (map-set member-reputation tx-sender (+ (get-member-reputation tx-sender) (/ amount u1000)))
        
        (ok new-contribution)
    )
)

(define-public (request-care-funding (amount uint) (description (string-utf8 256)))
    (let
        (
            (request-id (var-get next-request-id))
        )
        (asserts! (not (var-get emergency-pause)) (err u500))
        (asserts! (is-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (and (> amount u0) (<= amount MAX_FUND_REQUEST)) ERR_INVALID_AMOUNT)
        (asserts! (<= amount (var-get total-fund-balance)) ERR_INSUFFICIENT_FUNDS)
        
        ;; Create care request
        (map-set care-requests request-id
            {
                requester: tx-sender,
                amount: amount,
                description: description,
                approved: false,
                executed: false,
                created-at: stacks-block-height,
                approver: none
            }
        )
        
        ;; Increment request ID
        (var-set next-request-id (+ request-id u1))
        
        (ok request-id)
    )
)

(define-public (approve-care-request (request-id uint))
    (let
        (
            (request-data (unwrap! (get-care-request request-id) ERR_REQUEST_NOT_FOUND))
        )
        (asserts! (not (var-get emergency-pause)) (err u500))
        (asserts! (is-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (>= (calculate-voting-weight tx-sender) u1000000) ERR_NOT_AUTHORIZED) ;; Minimum voting weight
        (asserts! (not (get approved request-data)) (err u407)) ;; Already approved
        
        ;; Update request as approved
        (map-set care-requests request-id (merge request-data { approved: true, approver: (some tx-sender) }))
        
        ;; Increase approver reputation
        (map-set member-reputation tx-sender (+ (get-member-reputation tx-sender) u50))
        
        (ok true)
    )
)

(define-public (distribute-care-funds (request-id uint))
    (let
        (
            (request-data (unwrap! (get-care-request request-id) ERR_REQUEST_NOT_FOUND))
            (amount (get amount request-data))
            (requester (get requester request-data))
        )
        (asserts! (not (var-get emergency-pause)) (err u500))
        (asserts! (get approved request-data) ERR_REQUEST_NOT_APPROVED)
        (asserts! (not (get executed request-data)) (err u408)) ;; Already executed
        (asserts! (<= amount (var-get total-fund-balance)) ERR_INSUFFICIENT_FUNDS)
        
        ;; Transfer funds to requester
        (try! (as-contract (stx-transfer? amount tx-sender requester)))
        
        ;; Update request as executed
        (map-set care-requests request-id (merge request-data { executed: true }))
        
        ;; Update fund balance
        (var-set total-fund-balance (- (var-get total-fund-balance) amount))
        
        ;; Update total care received by member
        (map-set total-care-received requester (+ (get-total-care-received requester) amount))
        
        ;; Increase requester reputation for successful care receipt
        (map-set member-reputation requester (+ (get-member-reputation requester) u25))
        
        (ok amount)
    )
)

(define-public (emergency-withdraw (amount uint) (recipient principal))
    (begin
        (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
        (asserts! (var-get emergency-pause) (err u409)) ;; Emergency not active
        (asserts! (<= amount (var-get total-fund-balance)) ERR_INSUFFICIENT_FUNDS)
        
        ;; Transfer funds
        (try! (as-contract (stx-transfer? amount tx-sender recipient)))
        
        ;; Update fund balance
        (var-set total-fund-balance (- (var-get total-fund-balance) amount))
        
        (ok amount)
    )
)

(define-public (toggle-emergency-pause)
    (begin
        (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
        (var-set emergency-pause (not (var-get emergency-pause)))
        (ok (var-get emergency-pause))
    )
)

(define-public (update-member-reputation (member principal) (reputation-change int))
    (let
        (
            (current-reputation (get-member-reputation member))
            (new-reputation (if (< reputation-change 0)
                               (if (> (- reputation-change) (to-int current-reputation))
                                   u0
                                   (- current-reputation (to-uint (- reputation-change))))
                               (+ current-reputation (to-uint reputation-change))))
        )
        (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
        (asserts! (is-member member) ERR_MEMBER_NOT_FOUND)
        
        (map-set member-reputation member new-reputation)
        (ok new-reputation)
    )
)

;; Initialize contract
(begin
    (var-set total-fund-balance u0)
    (var-set next-request-id u1)
    (var-set total-members u0)
    (var-set emergency-pause false)
)

