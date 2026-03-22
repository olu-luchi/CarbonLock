;; CarbonLock - Carbon Credit Staking Protocol
;; Lock verified carbon offsets for yield without compromising environmental retirement commitments.
;;
;; Design principles:
;;   - Credits remain "retired" on-chain (immutable retirement flag) while staked
;;   - Yield is paid in a separate reward token (not the carbon credit itself)
;;   - Lock tiers incentivise longer commitments with higher APY
;;   - Only the contract owner can register verified credit batches
;;   - Stakers can claim accrued yield at any time; principal unlocks after the lock period

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER            (err u100))
(define-constant ERR-ALREADY-REGISTERED  (err u101))
(define-constant ERR-CREDIT-NOT-FOUND    (err u102))
(define-constant ERR-NOT-STAKER          (err u103))
(define-constant ERR-ALREADY-STAKED      (err u104))
(define-constant ERR-STAKE-NOT-FOUND     (err u105))
(define-constant ERR-STILL-LOCKED        (err u106))
(define-constant ERR-INVALID-TIER        (err u107))
(define-constant ERR-INVALID-AMOUNT      (err u108))
(define-constant ERR-INSUFFICIENT-REWARD (err u109))
(define-constant ERR-CREDIT-RETIRED      (err u110))
(define-constant ERR-CREDIT-NOT-RETIRED  (err u111))
(define-constant ERR-CONTRACT-PAUSED     (err u112))
(define-constant ERR-ZERO-YIELD          (err u113))

;; Lock tier IDs
(define-constant TIER-BRONZE  u1)   ;; 90 days  (~144 blocks/day * 90)
(define-constant TIER-SILVER  u2)   ;; 180 days
(define-constant TIER-GOLD    u3)   ;; 365 days
(define-constant TIER-DIAMOND u4)   ;; 730 days

;; Approximate Stacks block height durations (10-min blocks)
(define-constant BLOCKS-PER-DAY    u144)
(define-constant LOCK-BLOCKS-BRONZE  u12960)   ;; 90  days
(define-constant LOCK-BLOCKS-SILVER  u25920)   ;; 180 days
(define-constant LOCK-BLOCKS-GOLD    u52560)   ;; 365 days
(define-constant LOCK-BLOCKS-DIAMOND u105120)  ;; 730 days

;; Annual yield rates in basis points (1 bp = 0.01%)
;; Stored as raw bps; computed at claim time to avoid precision loss.
(define-constant YIELD-BPS-BRONZE  u300)   ;;  3.00% APY
(define-constant YIELD-BPS-SILVER  u600)   ;;  6.00% APY
(define-constant YIELD-BPS-GOLD    u1000)  ;; 10.00% APY
(define-constant YIELD-BPS-DIAMOND u1800)  ;; 18.00% APY

(define-constant BLOCKS-PER-YEAR   u52560)
(define-constant BPS-DENOMINATOR   u10000)

;; Maximum stakes a single address may hold simultaneously
(define-constant MAX-STAKES-PER-USER u20)

;; ---------------------------------------------------------------------------
;; Data variables
;; ---------------------------------------------------------------------------

(define-data-var contract-paused      bool  false)
(define-data-var total-staked         uint  u0)   ;; aggregate tonnes CO2 locked
(define-data-var total-yield-paid     uint  u0)   ;; total reward tokens distributed
(define-data-var reward-pool-balance  uint  u0)   ;; reward tokens deposited by owner
(define-data-var next-credit-id       uint  u1)
(define-data-var next-stake-id        uint  u1)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; Verified carbon credit batches registered by the owner
(define-map carbon-credits
  { credit-id: uint }
  {
    registry:        (string-ascii 64),   ;; e.g. "Verra VCS", "Gold Standard"
    serial-number:   (string-ascii 128),  ;; registry serial / issuance ID
    vintage-year:    uint,                ;; year the emission reduction occurred
    tonnes:          uint,                ;; CO2e tonnes in this batch
    remaining:       uint,                ;; tonnes not yet staked
    owner:           principal,           ;; who deposited / owns the batch
    retired:         bool,                ;; true once the batch is retired on-chain
    retirement-note: (string-ascii 256)   ;; retirement beneficiary / reason
  }
)

;; Stake records
(define-map stakes
  { stake-id: uint }
  {
    staker:          principal,
    credit-id:       uint,
    tonnes:          uint,
    tier:            uint,
    lock-height:     uint,   ;; block height when stake was created
    unlock-height:   uint,   ;; block height when principal can be withdrawn
    yield-bps:       uint,   ;; locked-in rate at time of staking
    claimed-yield:   uint,   ;; cumulative yield already claimed
    active:          bool
  }
)

;; Index: staker -> list of stake-ids (up to MAX-STAKES-PER-USER)
(define-map staker-stakes
  { staker: principal }
  { stake-ids: (list 20 uint) }
)

;; Per-staker statistics
(define-map staker-stats
  { staker: principal }
  {
    total-tonnes-staked:   uint,
    total-yield-claimed:   uint,
    active-stake-count:    uint
  }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (tier-to-lock-blocks (tier uint))
  (if (is-eq tier TIER-BRONZE)  LOCK-BLOCKS-BRONZE
  (if (is-eq tier TIER-SILVER)  LOCK-BLOCKS-SILVER
  (if (is-eq tier TIER-GOLD)    LOCK-BLOCKS-GOLD
  (if (is-eq tier TIER-DIAMOND) LOCK-BLOCKS-DIAMOND
  u0))))
)

(define-private (tier-to-yield-bps (tier uint))
  (if (is-eq tier TIER-BRONZE)  YIELD-BPS-BRONZE
  (if (is-eq tier TIER-SILVER)  YIELD-BPS-SILVER
  (if (is-eq tier TIER-GOLD)    YIELD-BPS-GOLD
  (if (is-eq tier TIER-DIAMOND) YIELD-BPS-DIAMOND
  u0))))
)

(define-private (valid-tier (tier uint))
  (or (is-eq tier TIER-BRONZE)
  (or (is-eq tier TIER-SILVER)
  (or (is-eq tier TIER-GOLD)
      (is-eq tier TIER-DIAMOND))))
)

;; Calculate accrued yield for a stake up to the current block.
;; Formula: tonnes * yield-bps * elapsed-blocks / (BLOCKS-PER-YEAR * BPS-DENOMINATOR)
(define-private (calc-accrued-yield (tonnes uint) (yield-bps uint) (from-block uint))
  (let (
    (current-block stacks-block-height)
    (elapsed (if (> current-block from-block)
                 (- current-block from-block)
                 u0))
  )
    (/ (* (* tonnes yield-bps) elapsed)
       (* BLOCKS-PER-YEAR BPS-DENOMINATOR))
  )
)

;; Append a stake-id to the staker's list (max MAX-STAKES-PER-USER entries).
(define-private (append-stake-id (staker principal) (stake-id uint))
  (let (
    (current (default-to { stake-ids: (list) }
               (map-get? staker-stakes { staker: staker })))
    (ids (get stake-ids current))
  )
    (match (as-max-len? (append ids stake-id) u20)
      new-ids (begin
        (map-set staker-stakes { staker: staker } { stake-ids: new-ids })
        (ok true)
      )
      ERR-INVALID-AMOUNT
    )
  )
)

(define-private (update-staker-stats-stake (staker principal) (tonnes uint))
  (let (
    (s (default-to
          { total-tonnes-staked: u0, total-yield-claimed: u0, active-stake-count: u0 }
          (map-get? staker-stats { staker: staker })))
  )
    (map-set staker-stats { staker: staker }
      {
        total-tonnes-staked:  (+ (get total-tonnes-staked s) tonnes),
        total-yield-claimed:  (get total-yield-claimed s),
        active-stake-count:   (+ (get active-stake-count s) u1)
      }
    )
  )
)

(define-private (update-staker-stats-unstake (staker principal) (tonnes uint) (yield-claimed uint))
  (let (
    (s (default-to
          { total-tonnes-staked: u0, total-yield-claimed: u0, active-stake-count: u0 }
          (map-get? staker-stats { staker: staker })))
    (active (get active-stake-count s))
  )
    (map-set staker-stats { staker: staker }
      {
        total-tonnes-staked:  (get total-tonnes-staked s),
        total-yield-claimed:  (+ (get total-yield-claimed s) yield-claimed),
        active-stake-count:   (if (> active u0) (- active u1) u0)
      }
    )
  )
)

(define-private (update-staker-stats-claim (staker principal) (yield-claimed uint))
  (let (
    (s (default-to
          { total-tonnes-staked: u0, total-yield-claimed: u0, active-stake-count: u0 }
          (map-get? staker-stats { staker: staker })))
  )
    (map-set staker-stats { staker: staker }
      {
        total-tonnes-staked:  (get total-tonnes-staked s),
        total-yield-claimed:  (+ (get total-yield-claimed s) yield-claimed),
        active-stake-count:   (get active-stake-count s)
      }
    )
  )
)

;; ---------------------------------------------------------------------------
;; Owner / Admin functions
;; ---------------------------------------------------------------------------

;; Pause or unpause the contract (emergency circuit breaker)
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (var-set contract-paused paused)
    (print { event: "pause-changed", paused: paused, block: stacks-block-height })
    (ok true)
  )
)

;; Deposit STX into the reward pool so yield can be paid out.
(define-public (deposit-reward-pool (amount uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set reward-pool-balance (+ (var-get reward-pool-balance) amount))
    (print { event: "reward-pool-deposit", amount: amount, new-balance: (var-get reward-pool-balance) })
    (ok true)
  )
)

;; Withdraw unused reward tokens (owner only)
(define-public (withdraw-reward-pool (amount uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (asserts! (<= amount (var-get reward-pool-balance)) ERR-INSUFFICIENT-REWARD)
    (var-set reward-pool-balance (- (var-get reward-pool-balance) amount))
    (try! (as-contract (stx-transfer? amount tx-sender CONTRACT-OWNER)))
    (print { event: "reward-pool-withdrawal", amount: amount })
    (ok true)
  )
)

;; Register a new verified carbon credit batch.
;; Credits must already be retired on the external registry.
;; The retirement-note records the beneficiary and project details.
(define-public (register-credit
    (registry        (string-ascii 64))
    (serial-number   (string-ascii 128))
    (vintage-year    uint)
    (tonnes          uint)
    (retirement-note (string-ascii 256)))
  (let (
    (credit-id (var-get next-credit-id))
  )
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (not (var-get contract-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (> tonnes u0) ERR-INVALID-AMOUNT)
    (asserts! (> vintage-year u1990) ERR-INVALID-AMOUNT)
    (map-insert carbon-credits { credit-id: credit-id }
      {
        registry:        registry,
        serial-number:   serial-number,
        vintage-year:    vintage-year,
        tonnes:          tonnes,
        remaining:       tonnes,
        owner:           tx-sender,
        retired:         true,
        retirement-note: retirement-note
      }
    )
    (var-set next-credit-id (+ credit-id u1))
    (print {
      event:         "credit-registered",
      credit-id:     credit-id,
      registry:      registry,
      serial-number: serial-number,
      vintage-year:  vintage-year,
      tonnes:        tonnes,
      block:         stacks-block-height
    })
    (ok credit-id)
  )
)

;; ---------------------------------------------------------------------------
;; Staking functions
;; ---------------------------------------------------------------------------

;; Stake a number of tonnes from a registered credit batch.
;; The credit remains permanently retired -- staking never undoes retirement.
(define-public (stake (credit-id uint) (tonnes uint) (tier uint))
  (let (
    (stake-id    (var-get next-stake-id))
    (credit      (unwrap! (map-get? carbon-credits { credit-id: credit-id }) ERR-CREDIT-NOT-FOUND))
    (lock-blocks (tier-to-lock-blocks tier))
    (yield-bps   (tier-to-yield-bps tier))
  )
    (asserts! (not (var-get contract-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (valid-tier tier) ERR-INVALID-TIER)
    (asserts! (> tonnes u0) ERR-INVALID-AMOUNT)
    (asserts! (> lock-blocks u0) ERR-INVALID-TIER)
    ;; Credit must be retired to maintain environmental integrity
    (asserts! (get retired credit) ERR-CREDIT-NOT-RETIRED)
    ;; Enough remaining tonnes in the batch
    (asserts! (>= (get remaining credit) tonnes) ERR-INVALID-AMOUNT)

    ;; Reserve tonnes in the credit batch
    (map-set carbon-credits { credit-id: credit-id }
      (merge credit { remaining: (- (get remaining credit) tonnes) })
    )

    ;; Create stake record
    (map-insert stakes { stake-id: stake-id }
      {
        staker:        tx-sender,
        credit-id:     credit-id,
        tonnes:        tonnes,
        tier:          tier,
        lock-height:   stacks-block-height,
        unlock-height: (+ stacks-block-height lock-blocks),
        yield-bps:     yield-bps,
        claimed-yield: u0,
        active:        true
      }
    )

    (try! (append-stake-id tx-sender stake-id))
    (var-set total-staked (+ (var-get total-staked) tonnes))
    (update-staker-stats-stake tx-sender tonnes)
    (var-set next-stake-id (+ stake-id u1))

    (print {
      event:         "staked",
      stake-id:      stake-id,
      staker:        tx-sender,
      credit-id:     credit-id,
      tonnes:        tonnes,
      tier:          tier,
      unlock-height: (+ stacks-block-height lock-blocks),
      yield-bps:     yield-bps,
      block:         stacks-block-height
    })
    (ok stake-id)
  )
)

;; Claim accrued yield for a stake without unstaking.
(define-public (claim-yield (stake-id uint))
  (let (
    (stake-record   (unwrap! (map-get? stakes { stake-id: stake-id }) ERR-STAKE-NOT-FOUND))
    (accrued (calc-accrued-yield
                (get tonnes stake-record)
                (get yield-bps stake-record)
                (get lock-height stake-record)))
    (already-claimed (get claimed-yield stake-record))
    (claimable (if (> accrued already-claimed)
                   (- accrued already-claimed)
                   u0))
  )
    (asserts! (not (var-get contract-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-eq tx-sender (get staker stake-record)) ERR-NOT-STAKER)
    (asserts! (get active stake-record) ERR-STAKE-NOT-FOUND)
    (asserts! (> claimable u0) ERR-ZERO-YIELD)
    (asserts! (<= claimable (var-get reward-pool-balance)) ERR-INSUFFICIENT-REWARD)

    ;; Update claimed yield in stake record
    (map-set stakes { stake-id: stake-id }
      (merge stake-record { claimed-yield: (+ already-claimed claimable) })
    )

    (var-set reward-pool-balance (- (var-get reward-pool-balance) claimable))
    (var-set total-yield-paid (+ (var-get total-yield-paid) claimable))
    (try! (as-contract (stx-transfer? claimable tx-sender (get staker stake-record))))
    (update-staker-stats-claim tx-sender claimable)

    (print {
      event:     "yield-claimed",
      stake-id:  stake-id,
      staker:    tx-sender,
      claimable: claimable,
      block:     stacks-block-height
    })
    (ok claimable)
  )
)

;; Unstake after the lock period expires.
;; Any unclaimed yield is automatically paid out at the same time.
(define-public (unstake (stake-id uint))
  (let (
    (stake-record   (unwrap! (map-get? stakes { stake-id: stake-id }) ERR-STAKE-NOT-FOUND))
    (credit  (unwrap! (map-get? carbon-credits { credit-id: (get credit-id stake-record) }) ERR-CREDIT-NOT-FOUND))
    (accrued (calc-accrued-yield
                (get tonnes stake-record)
                (get yield-bps stake-record)
                (get lock-height stake-record)))
    (already-claimed (get claimed-yield stake-record))
    (final-yield (if (> accrued already-claimed)
                     (- accrued already-claimed)
                     u0))
  )
    (asserts! (not (var-get contract-paused)) ERR-CONTRACT-PAUSED)
    (asserts! (is-eq tx-sender (get staker stake-record)) ERR-NOT-STAKER)
    (asserts! (get active stake-record) ERR-STAKE-NOT-FOUND)
    (asserts! (>= stacks-block-height (get unlock-height stake-record)) ERR-STILL-LOCKED)

    ;; Return tonnes to the credit batch's remaining supply
    (map-set carbon-credits { credit-id: (get credit-id stake-record) }
      (merge credit { remaining: (+ (get remaining credit) (get tonnes stake-record)) })
    )

    ;; Mark stake as inactive and record final yield
    (map-set stakes { stake-id: stake-id }
      (merge stake-record {
        active:        false,
        claimed-yield: (+ already-claimed final-yield)
      })
    )

    ;; Reduce global staked total
    (let ((staked-total (var-get total-staked)))
      (var-set total-staked
        (if (>= staked-total (get tonnes stake-record))
            (- staked-total (get tonnes stake-record))
            u0))
    )

    ;; Pay out remaining yield if any
    (if (> final-yield u0)
      (begin
        (asserts! (<= final-yield (var-get reward-pool-balance)) ERR-INSUFFICIENT-REWARD)
        (var-set reward-pool-balance (- (var-get reward-pool-balance) final-yield))
        (var-set total-yield-paid (+ (var-get total-yield-paid) final-yield))
        (try! (as-contract (stx-transfer? final-yield tx-sender (get staker stake-record))))
      )
      true
    )

    (update-staker-stats-unstake tx-sender (get tonnes stake-record) final-yield)

    (print {
      event:       "unstaked",
      stake-id:    stake-id,
      staker:      tx-sender,
      tonnes:      (get tonnes stake-record),
      final-yield: final-yield,
      block:       stacks-block-height
    })
    (ok { tonnes: (get tonnes stake-record), final-yield: final-yield })
  )
)

;; ---------------------------------------------------------------------------
;; Read-only functions
;; ---------------------------------------------------------------------------

(define-read-only (get-credit (credit-id uint))
  (map-get? carbon-credits { credit-id: credit-id })
)

(define-read-only (get-stake (stake-id uint))
  (map-get? stakes { stake-id: stake-id })
)

(define-read-only (get-staker-stakes (staker principal))
  (default-to { stake-ids: (list) }
    (map-get? staker-stakes { staker: staker }))
)

(define-read-only (get-staker-stats (staker principal))
  (default-to
    { total-tonnes-staked: u0, total-yield-claimed: u0, active-stake-count: u0 }
    (map-get? staker-stats { staker: staker }))
)

;; Return pending (unclaimed) yield for a stake at the current block.
(define-read-only (get-pending-yield (stake-id uint))
  (match (map-get? stakes { stake-id: stake-id })
    stake-record
      (let (
        (accrued (calc-accrued-yield
                    (get tonnes stake-record)
                    (get yield-bps stake-record)
                    (get lock-height stake-record)))
        (already (get claimed-yield stake-record))
      )
        (ok (if (> accrued already) (- accrued already) u0))
      )
    ERR-STAKE-NOT-FOUND
  )
)

;; Protocol-level statistics
(define-read-only (get-protocol-stats)
  {
    total-staked:        (var-get total-staked),
    total-yield-paid:    (var-get total-yield-paid),
    reward-pool-balance: (var-get reward-pool-balance),
    next-credit-id:      (var-get next-credit-id),
    next-stake-id:       (var-get next-stake-id),
    paused:              (var-get contract-paused)
  }
)

;; Estimate total yield for a hypothetical stake (for UI preview)
(define-read-only (estimate-yield (tonnes uint) (tier uint) (blocks uint))
  (let (
    (yield-bps (tier-to-yield-bps tier))
  )
    (if (is-eq yield-bps u0)
        (err ERR-INVALID-TIER)
        (ok (/ (* (* tonnes yield-bps) blocks)
               (* BLOCKS-PER-YEAR BPS-DENOMINATOR)))
    )
  )
)

;; Return the lock duration and APY for a given tier
(define-read-only (get-tier-info (tier uint))
  (if (not (valid-tier tier))
    (err ERR-INVALID-TIER)
    (ok {
      tier:        tier,
      lock-blocks: (tier-to-lock-blocks tier),
      yield-bps:   (tier-to-yield-bps tier)
    })
  )
)

;; Check whether a specific stake is currently eligible for unstaking
(define-read-only (can-unstake (stake-id uint))
  (match (map-get? stakes { stake-id: stake-id })
    stake-record (ok (and
                (get active stake-record)
                (>= stacks-block-height (get unlock-height stake-record))))
    (err ERR-STAKE-NOT-FOUND)
  )
)
