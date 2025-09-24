;; SeniorDAO - Governance DAO Contract
;; A smart contract for managing DAO governance, proposals, and voting

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u401))
(define-constant ERR_PROPOSAL_NOT_FOUND (err u402))
(define-constant ERR_ALREADY_VOTED (err u403))
(define-constant ERR_VOTING_ENDED (err u404))
(define-constant ERR_PROPOSAL_ACTIVE (err u405))
(define-constant ERR_INSUFFICIENT_WEIGHT (err u406))
(define-constant MIN_PROPOSAL_WEIGHT u500000) ;; Minimum weight to create proposal
(define-constant VOTING_PERIOD u1440) ;; 1440 blocks (~24 hours)
(define-constant QUORUM_THRESHOLD u60) ;; 60% quorum required

;; Data Variables
(define-data-var next-proposal-id uint u1)
(define-data-var total-dao-members uint u0)
(define-data-var dao-treasury uint u0)
(define-data-var proposal-fee uint u50000) ;; Fee to create proposal (0.05 STX)

;; Data Maps
(define-map dao-members principal 
    {
        joined-at: uint,
        contribution-total: uint,
        proposals-created: uint,
        votes-cast: uint,
        member-tier: uint ;; 1=Basic, 2=Silver, 3=Gold, 4=Elder
    }
)

(define-map proposals
    uint
    {
        proposer: principal,
        title: (string-utf8 256),
        description: (string-utf8 512),
        proposal-type: (string-ascii 64), ;; "funding", "governance", "emergency"
        target-contract: (optional principal),
        target-function: (optional (string-utf8 128)),
        parameters: (optional (string-utf8 256)),
        amount-requested: uint,
        start-block: uint,
        end-block: uint,
        yes-votes: uint,
        no-votes: uint,
        total-weight-voted: uint,
        executed: bool,
        passed: (optional bool)
    }
)

(define-map votes
    { proposal-id: uint, voter: principal }
    { 
        vote: bool, ;; true = yes, false = no
        weight: uint,
        voted-at: uint
    }
)

(define-map member-delegations principal (optional principal)) ;; delegate voting power
(define-map proposal-supporters uint (list 200 principal))

;; Read-only functions
(define-read-only (get-dao-member (member principal))
    (map-get? dao-members member)
)

(define-read-only (get-proposal (proposal-id uint))
    (map-get? proposals proposal-id)
)

(define-read-only (get-vote (proposal-id uint) (voter principal))
    (map-get? votes { proposal-id: proposal-id, voter: voter })
)

(define-read-only (get-next-proposal-id)
    (var-get next-proposal-id)
)

(define-read-only (get-total-dao-members)
    (var-get total-dao-members)
)

(define-read-only (get-dao-treasury)
    (var-get dao-treasury)
)

(define-read-only (is-dao-member (account principal))
    (is-some (get-dao-member account))
)

(define-read-only (get-member-tier (member principal))
    (match (get-dao-member member)
        member-data (get member-tier member-data)
        u1
    )
)

(define-read-only (calculate-member-voting-weight (member principal))
    (let
        (
            (member-data (default-to 
                { joined-at: u0, contribution-total: u0, proposals-created: u0, votes-cast: u0, member-tier: u1 }
                (get-dao-member member)
            ))
            (base-weight (get contribution-total member-data))
            (tier-multiplier (get member-tier member-data))
            (activity-bonus (* (+ (get proposals-created member-data) (get votes-cast member-data)) u1000))
        )
        (* (+ base-weight activity-bonus) tier-multiplier)
    )
)

(define-read-only (is-proposal-active (proposal-id uint))
    (match (get-proposal proposal-id)
        proposal-data (and 
            (<= (get start-block proposal-data) stacks-block-height)
            (> (get end-block proposal-data) stacks-block-height)
            (not (get executed proposal-data))
        )
        false
    )
)

(define-read-only (calculate-quorum-needed)
    (/ (* (var-get total-dao-members) QUORUM_THRESHOLD) u100)
)

(define-read-only (has-user-voted (proposal-id uint) (voter principal))
    (is-some (get-vote proposal-id voter))
)

(define-read-only (get-proposal-result (proposal-id uint))
    (match (get-proposal proposal-id)
        proposal-data 
        (some (let
            (
                (yes-votes (get yes-votes proposal-data))
                (no-votes (get no-votes proposal-data))
                (total-votes (+ yes-votes no-votes))
                (quorum-met (>= total-votes (calculate-quorum-needed)))
                (majority (> yes-votes no-votes))
            )
            {
                proposal-id: proposal-id,
                yes-votes: yes-votes,
                no-votes: no-votes,
                total-votes: total-votes,
                quorum-met: quorum-met,
                passed: (and quorum-met majority),
                voting-ended: (> stacks-block-height (get end-block proposal-data))
            }
        ))
        none
    )
)

;; Public functions
(define-public (register-dao-member (initial-contribution uint))
    (let
        (
            (existing-member (get-dao-member tx-sender))
            (member-tier (if (>= initial-contribution u5000000) u4 ;; Elder tier - 5+ STX
                        (if (>= initial-contribution u2000000) u3 ;; Gold tier - 2+ STX
                        (if (>= initial-contribution u500000) u2 ;; Silver tier - 0.5+ STX
                        u1)))) ;; Basic tier
        )
        (asserts! (is-none existing-member) (err u407)) ;; Already registered
        (asserts! (>= initial-contribution u100000) (err u408)) ;; Minimum contribution
        
        ;; Transfer initial contribution to DAO treasury
        (try! (stx-transfer? initial-contribution tx-sender (as-contract tx-sender)))
        
        ;; Register member
        (map-set dao-members tx-sender
            {
                joined-at: stacks-block-height,
                contribution-total: initial-contribution,
                proposals-created: u0,
                votes-cast: u0,
                member-tier: member-tier
            }
        )
        
        ;; Update DAO state
        (var-set total-dao-members (+ (var-get total-dao-members) u1))
        (var-set dao-treasury (+ (var-get dao-treasury) initial-contribution))
        
        (ok member-tier)
    )
)

(define-public (submit-proposal 
    (title (string-utf8 256))
    (description (string-utf8 512))
    (proposal-type (string-ascii 64))
    (amount-requested uint)
    (target-contract (optional principal))
    (target-function (optional (string-utf8 128)))
    (parameters (optional (string-utf8 256)))
)
    (let
        (
            (proposal-id (var-get next-proposal-id))
            (member-weight (calculate-member-voting-weight tx-sender))
        )
        (asserts! (is-dao-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (>= member-weight MIN_PROPOSAL_WEIGHT) ERR_INSUFFICIENT_WEIGHT)
        
        ;; Pay proposal fee
        (try! (stx-transfer? (var-get proposal-fee) tx-sender (as-contract tx-sender)))
        
        ;; Create proposal
        (map-set proposals proposal-id
            {
                proposer: tx-sender,
                title: title,
                description: description,
                proposal-type: proposal-type,
                target-contract: target-contract,
                target-function: target-function,
                parameters: parameters,
                amount-requested: amount-requested,
                start-block: stacks-block-height,
                end-block: (+ stacks-block-height VOTING_PERIOD),
                yes-votes: u0,
                no-votes: u0,
                total-weight-voted: u0,
                executed: false,
                passed: none
            }
        )
        
        ;; Update member stats
        (match (get-dao-member tx-sender)
            member-data (map-set dao-members tx-sender 
                (merge member-data { proposals-created: (+ (get proposals-created member-data) u1) })
            )
            false
        )
        
        ;; Update DAO treasury and increment proposal ID
        (var-set dao-treasury (+ (var-get dao-treasury) (var-get proposal-fee)))
        (var-set next-proposal-id (+ proposal-id u1))
        
        (ok proposal-id)
    )
)

(define-public (cast-vote (proposal-id uint) (vote bool))
    (let
        (
            (proposal-data (unwrap! (get-proposal proposal-id) ERR_PROPOSAL_NOT_FOUND))
            (voter-weight (calculate-member-voting-weight tx-sender))
            (vote-key { proposal-id: proposal-id, voter: tx-sender })
        )
        (asserts! (is-dao-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (is-proposal-active proposal-id) ERR_VOTING_ENDED)
        (asserts! (is-none (get-vote proposal-id tx-sender)) ERR_ALREADY_VOTED)
        (asserts! (> voter-weight u0) ERR_INSUFFICIENT_WEIGHT)
        
        ;; Record vote
        (map-set votes vote-key
            {
                vote: vote,
                weight: voter-weight,
                voted-at: stacks-block-height
            }
        )
        
        ;; Update proposal vote counts
        (map-set proposals proposal-id
            (merge proposal-data
                {
                    yes-votes: (if vote 
                                  (+ (get yes-votes proposal-data) voter-weight)
                                  (get yes-votes proposal-data)),
                    no-votes: (if vote
                                 (get no-votes proposal-data)
                                 (+ (get no-votes proposal-data) voter-weight)),
                    total-weight-voted: (+ (get total-weight-voted proposal-data) voter-weight)
                }
            )
        )
        
        ;; Update member vote count
        (match (get-dao-member tx-sender)
            member-data (map-set dao-members tx-sender 
                (merge member-data { votes-cast: (+ (get votes-cast member-data) u1) })
            )
            false
        )
        
        (ok voter-weight)
    )
)

(define-public (execute-proposal (proposal-id uint))
    (let
        (
            (proposal-data (unwrap! (get-proposal proposal-id) ERR_PROPOSAL_NOT_FOUND))
            (result (unwrap! (get-proposal-result proposal-id) ERR_PROPOSAL_NOT_FOUND))
        )
        (asserts! (is-dao-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (not (is-proposal-active proposal-id)) ERR_PROPOSAL_ACTIVE)
        (asserts! (not (get executed proposal-data)) (err u409)) ;; Already executed
        (asserts! (get passed result) (err u410)) ;; Proposal did not pass
        
        ;; Mark as executed
        (map-set proposals proposal-id (merge proposal-data { executed: true, passed: (some true) }))
        
        ;; Execute based on proposal type
        (if (is-eq (get proposal-type proposal-data) "funding")
            (begin
                ;; Transfer funds if funding proposal
                (if (> (get amount-requested proposal-data) u0)
                    (try! (as-contract (stx-transfer? (get amount-requested proposal-data) tx-sender (get proposer proposal-data))))
                    true
                )
                ;; Update treasury
                (var-set dao-treasury (- (var-get dao-treasury) (get amount-requested proposal-data)))
            )
            true ;; For non-funding proposals, just mark as executed
        )
        
        (ok true)
    )
)

(define-public (upgrade-member-tier (target-member principal) (new-tier uint))
    (begin
        (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
        (asserts! (and (>= new-tier u1) (<= new-tier u4)) (err u411)) ;; Invalid tier
        
        (match (get-dao-member target-member)
            member-data (begin
                (map-set dao-members target-member (merge member-data { member-tier: new-tier }))
                (ok new-tier)
            )
            ERR_NOT_AUTHORIZED
        )
    )
)

(define-public (contribute-to-treasury (amount uint))
    (begin
        (asserts! (is-dao-member tx-sender) ERR_NOT_AUTHORIZED)
        (asserts! (> amount u0) (err u412)) ;; Invalid amount
        
        ;; Transfer to treasury
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        ;; Update member contribution and treasury
        (match (get-dao-member tx-sender)
            member-data (map-set dao-members tx-sender 
                (merge member-data { contribution-total: (+ (get contribution-total member-data) amount) })
            )
            false
        )
        
        (var-set dao-treasury (+ (var-get dao-treasury) amount))
        (ok amount)
    )
)

;; Initialize contract
(begin
    (var-set next-proposal-id u1)
    (var-set total-dao-members u0)
    (var-set dao-treasury u0)
    (var-set proposal-fee u50000)
)

