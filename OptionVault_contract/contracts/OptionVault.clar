;; OptionVault - AMM pool for on-chain Bitcoin options and derivatives
;; Deep liquidity layer enabling trustless premium markets and volatility
;; exposure on Stacks.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED         (err u100))
(define-constant ERR-INVALID-AMOUNT         (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE   (err u102))
(define-constant ERR-OPTION-NOT-FOUND       (err u103))
(define-constant ERR-OPTION-EXPIRED         (err u104))
(define-constant ERR-OPTION-NOT-EXPIRED     (err u105))
(define-constant ERR-OPTION-ALREADY-SETTLED (err u106))
(define-constant ERR-OPTION-NOT-EXERCISABLE (err u107))
(define-constant ERR-POOL-INSUFFICIENT-LIQ  (err u108))
(define-constant ERR-SLIPPAGE-TOO-HIGH      (err u109))
(define-constant ERR-INVALID-STRIKE         (err u110))
(define-constant ERR-INVALID-EXPIRY         (err u111))
(define-constant ERR-INVALID-OPTION-TYPE    (err u112))
(define-constant ERR-WRITER-ONLY            (err u113))
(define-constant ERR-HOLDER-ONLY            (err u114))
(define-constant ERR-ALREADY-EXERCISED      (err u115))
(define-constant ERR-PRICE-FEED-STALE       (err u116))
(define-constant ERR-PAUSED                 (err u117))
(define-constant ERR-MIN-LIQUIDITY          (err u118))
(define-constant ERR-MAX-UTILIZATION        (err u119))
(define-constant ERR-INVALID-FEE            (err u120))

;; Option types
(define-constant OPTION-TYPE-CALL u1)
(define-constant OPTION-TYPE-PUT  u2)

;; Option status
(define-constant STATUS-ACTIVE    u1)
(define-constant STATUS-EXERCISED u2)
(define-constant STATUS-EXPIRED   u3)
(define-constant STATUS-SETTLED   u4)

;; Precision: 6 decimal places (1_000_000 = 1.0)
(define-constant PRECISION u1000000)

;; Minimum blocks before expiry is considered valid (~1 day at ~10 min/block)
(define-constant MIN-EXPIRY-BLOCKS u144)

;; Maximum option duration in blocks (~90 days)
(define-constant MAX-EXPIRY-BLOCKS u12960)

;; Price feed staleness threshold in blocks
(define-constant PRICE-FEED-MAX-AGE u10)

;; Max utilization ratio of the pool (80% = 800000 / 1000000)
(define-constant MAX-UTILIZATION-RATIO u800000)

;; Minimum pool liquidity bootstrap threshold (in uSTX)
(define-constant MIN-POOL-LIQUIDITY u1000000000)

;; Protocol fee cap (5% = 50000 / 1000000)
(define-constant MAX-PROTOCOL-FEE u50000)

;; ============================================================
;; DATA VARIABLES
;; ============================================================

(define-data-var contract-paused bool false)
(define-data-var next-option-id uint u1)

;; Pool state
(define-data-var pool-total-liquidity uint u0)   ;; total uSTX in vault
(define-data-var pool-locked-collateral uint u0) ;; uSTX locked as option collateral
(define-data-var pool-collected-fees uint u0)    ;; accumulated protocol fees

;; Fee configuration (per million)
(define-data-var protocol-fee-rate uint u3000)   ;; 0.3% default
(define-data-var lp-fee-rate uint u7000)         ;; 0.7% default

;; Price oracle
(define-data-var btc-price-usd uint u0)          ;; BTC/USD price * PRECISION
(define-data-var price-last-updated uint u0)     ;; stacks-block-height of last update
(define-data-var oracle-address principal CONTRACT-OWNER)

;; LP token supply tracking
(define-data-var lp-total-supply uint u0)

;; Implied volatility (annualized, * PRECISION)
;; Example: 80% IV = 800000
(define-data-var implied-volatility uint u800000)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; LP positions: tracks each provider's share tokens
(define-map lp-positions
  { provider: principal }
  {
    shares: uint,             ;; LP share tokens held
    deposited: uint,          ;; uSTX originally deposited
    last-deposit-block: uint
  }
)

;; Options registry
(define-map options
  { option-id: uint }
  {
    writer: principal,        ;; option seller (always the vault in AMM model)
    holder: principal,        ;; option buyer
    option-type: uint,        ;; OPTION-TYPE-CALL or OPTION-TYPE-PUT
    strike-price: uint,       ;; exercise price in USD * PRECISION
    expiry-block: uint,       ;; Stacks block height at expiry
    notional: uint,           ;; uSTX notional size
    collateral: uint,         ;; uSTX locked as collateral
    premium-paid: uint,       ;; total uSTX premium paid by buyer
    status: uint,             ;; STATUS-* constant
    created-at: uint          ;; block height of option creation
  }
)

;; Per-holder option index for enumeration
(define-map holder-options
  { holder: principal, index: uint }
  { option-id: uint }
)

(define-map holder-option-count
  { holder: principal }
  { count: uint }
)

;; Pool utilization snapshots
(define-map utilization-history
  { snapshot-block: uint }
  { ratio: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (assert-not-paused)
  (if (var-get contract-paused)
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

;; Safe multiply-then-divide: (a * b) / denom
(define-private (mul-div (a uint) (b uint) (denom uint))
  (/ (* a b) denom)
)

(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

(define-private (max-uint (a uint) (b uint))
  (if (>= a b) a b)
)

;; Returns true when the oracle price is recent enough to be trusted
(define-private (price-is-fresh)
  (let ((last-update (var-get price-last-updated)))
    (if (is-eq last-update u0)
      false
      (<= (- stacks-block-height last-update) PRICE-FEED-MAX-AGE)
    )
  )
)

;; uSTX available for new collateral commitments
(define-private (available-liquidity)
  (let (
    (total  (var-get pool-total-liquidity))
    (locked (var-get pool-locked-collateral))
  )
    (if (>= total locked) (- total locked) u0)
  )
)

;; Pool utilization ratio scaled by PRECISION
(define-private (utilization-ratio)
  (let (
    (total  (var-get pool-total-liquidity))
    (locked (var-get pool-locked-collateral))
  )
    (if (is-eq total u0)
      u0
      (mul-div locked PRECISION total)
    )
  )
)

;; Integer square root via 6-step Newton-Raphson.
;; Operates on PRECISION^2-scaled integers for adequate resolution.
(define-private (approximate-sqrt (x uint))
  (if (is-eq x u0)
    u0
    (let (
      (g0 (max-uint u1 (/ x u2)))
      (g1 (/ (+ g0 (/ x g0)) u2))
      (g2 (/ (+ g1 (/ x g1)) u2))
      (g3 (/ (+ g2 (/ x g2)) u2))
      (g4 (/ (+ g3 (/ x g3)) u2))
      (g5 (/ (+ g4 (/ x g4)) u2))
      (g6 (/ (+ g5 (/ x g5)) u2))
    )
      g6
    )
  )
)

;; Black-Scholes-inspired on-chain premium approximation.
;;
;; time_value = notional * (IV/PRECISION) * sqrt(T / T_year)
;; intrinsic  = notional * |spot - strike| / spot  (ITM only, else 0)
;; spread     = 0.1% of notional (market-maker buffer)
;; premium    = max(intrinsic, time_value) + spread
;;
;; T_year = 365 * 144 = 52560 blocks.
;; All prices are * PRECISION; result is raw uSTX (no additional scaling).
(define-private (compute-premium
  (notional uint)
  (strike uint)
  (spot uint)
  (iv uint)
  (blocks-to-expiry uint)
  (option-type uint)
)
  (let (
    (annual-blocks u52560)
    ;; Scale by PRECISION^2 before sqrt to keep integer precision
    (scaled-t  (mul-div blocks-to-expiry (* PRECISION PRECISION) annual-blocks))
    ;; sqrt-t ~ sqrt(T / T_year) * PRECISION
    (sqrt-t    (approximate-sqrt scaled-t))
    ;; time_value = notional * IV/PRECISION * sqrt-t/PRECISION
    (time-value (mul-div (mul-div notional iv PRECISION) sqrt-t PRECISION))
    (intrinsic
      (if (is-eq option-type OPTION-TYPE-CALL)
        (if (> spot strike) (mul-div notional (- spot strike) spot) u0)
        (if (> strike spot) (mul-div notional (- strike spot) spot) u0)
      )
    )
    (spread (/ notional u1000))
  )
    (+ (max-uint intrinsic time-value) spread)
  )
)

;; Required collateral to write an option:
;;   CALL -> full notional (worst-case: BTC goes to infinity)
;;   PUT  -> notional * strike / spot, capped at 2x notional
(define-private (compute-collateral
  (notional uint)
  (strike uint)
  (spot uint)
  (option-type uint)
)
  (if (is-eq option-type OPTION-TYPE-CALL)
    notional
    (min-uint (* notional u2) (mul-div notional strike spot))
  )
)

;; Append an option to a holder's enumerable index
(define-private (index-option-for-holder (holder principal) (option-id uint))
  (let (
    (current-count
      (default-to u0
        (get count (map-get? holder-option-count { holder: holder }))
      )
    )
  )
    (map-set holder-options
      { holder: holder, index: current-count }
      { option-id: option-id }
    )
    (map-set holder-option-count
      { holder: holder }
      { count: (+ current-count u1) }
    )
  )
)

;; LP shares to mint for a given deposit at current pool NAV
(define-private (compute-shares (deposit-amount uint))
  (let (
    (total-supply    (var-get lp-total-supply))
    (total-liquidity (var-get pool-total-liquidity))
  )
    (if (or (is-eq total-supply u0) (is-eq total-liquidity u0))
      deposit-amount  ;; bootstrap 1:1
      (mul-div deposit-amount total-supply total-liquidity)
    )
  )
)

;; uSTX to return when burning LP shares
(define-private (compute-redemption (shares uint))
  (let (
    (total-supply    (var-get lp-total-supply))
    (total-liquidity (var-get pool-total-liquidity))
  )
    (if (is-eq total-supply u0)
      u0
      (mul-div shares total-liquidity total-supply)
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-pool-state)
  {
    total-liquidity:     (var-get pool-total-liquidity),
    locked-collateral:   (var-get pool-locked-collateral),
    available-liquidity: (available-liquidity),
    collected-fees:      (var-get pool-collected-fees),
    utilization:         (utilization-ratio),
    lp-total-supply:     (var-get lp-total-supply),
    paused:              (var-get contract-paused),
    btc-price:           (var-get btc-price-usd),
    price-last-updated:  (var-get price-last-updated),
    implied-volatility:  (var-get implied-volatility)
  }
)

(define-read-only (get-option (option-id uint))
  (map-get? options { option-id: option-id })
)

(define-read-only (get-lp-position (provider principal))
  (map-get? lp-positions { provider: provider })
)

;; Current redemption value of a provider's LP shares (in uSTX)
(define-read-only (get-lp-value (provider principal))
  (match (map-get? lp-positions { provider: provider })
    pos (compute-redemption (get shares pos))
    u0
  )
)

;; Quote a hypothetical option premium without side effects
(define-read-only (quote-premium
  (notional uint)
  (strike-price uint)
  (expiry-block uint)
  (option-type uint)
)
  (let (
    (spot          (var-get btc-price-usd))
    (iv            (var-get implied-volatility))
    (current-block stacks-block-height)
  )
    (if (or (is-eq spot u0) (not (price-is-fresh)))
      (err ERR-PRICE-FEED-STALE)
      (if (<= expiry-block current-block)
        (err ERR-INVALID-EXPIRY)
        (let (
          (blocks-left   (- expiry-block current-block))
          (raw-premium   (compute-premium notional strike-price spot iv blocks-left option-type))
          (protocol-fee  (mul-div raw-premium (var-get protocol-fee-rate) PRECISION))
          (lp-fee        (mul-div raw-premium (var-get lp-fee-rate) PRECISION))
          (total-premium (+ raw-premium protocol-fee lp-fee))
          (collateral    (compute-collateral notional strike-price spot option-type))
        )
          (ok {
            base-premium:        raw-premium,
            protocol-fee:        protocol-fee,
            lp-fee:              lp-fee,
            total-premium:       total-premium,
            required-collateral: collateral,
            spot-price:          spot,
            blocks-to-expiry:    blocks-left
          })
        )
      )
    )
  )
)

(define-read-only (get-holder-option-count (holder principal))
  (default-to u0 (get count (map-get? holder-option-count { holder: holder })))
)

(define-read-only (get-holder-option-at (holder principal) (index uint))
  (map-get? holder-options { holder: holder, index: index })
)

;; Returns true when the option is currently in-the-money at oracle price
(define-read-only (is-option-in-the-money (option-id uint))
  (match (map-get? options { option-id: option-id })
    opt
    (let (
      (spot   (var-get btc-price-usd))
      (strike (get strike-price opt))
      (otype  (get option-type opt))
    )
      (if (is-eq otype OPTION-TYPE-CALL)
        (> spot strike)
        (> strike spot)
      )
    )
    false
  )
)

;; Intrinsic payout for an option at the current oracle price (0 if OTM)
(define-read-only (get-payout (option-id uint))
  (match (map-get? options { option-id: option-id })
    opt
    (let (
      (spot     (var-get btc-price-usd))
      (strike   (get strike-price opt))
      (notional (get notional opt))
      (otype    (get option-type opt))
    )
      (if (is-eq otype OPTION-TYPE-CALL)
        (if (> spot strike) (mul-div notional (- spot strike) spot) u0)
        (if (> strike spot) (mul-div notional (- strike spot) spot) u0)
      )
    )
    u0
  )
)

(define-read-only (get-utilization-snapshot (snapshot-block uint))
  (map-get? utilization-history { snapshot-block: snapshot-block })
)

(define-read-only (get-oracle-address)
  (var-get oracle-address)
)

;; ============================================================
;; ORACLE MANAGEMENT
;; ============================================================

;; Update the BTC/USD reference price.
;; Caller must be the designated oracle address.
;; Price is expressed as USD * PRECISION (e.g. $65,000 -> u65000000000).
(define-public (update-price (new-price uint))
  (begin
    (asserts! (is-eq tx-sender (var-get oracle-address)) ERR-NOT-AUTHORIZED)
    (asserts! (> new-price u0) ERR-INVALID-AMOUNT)
    (var-set btc-price-usd new-price)
    (var-set price-last-updated stacks-block-height)
    (ok true)
  )
)

;; Update annualized implied volatility (* PRECISION).
;; Acceptable range: 1% (u10000) to 500% (u5000000).
(define-public (update-implied-volatility (new-iv uint))
  (begin
    (asserts! (is-eq tx-sender (var-get oracle-address)) ERR-NOT-AUTHORIZED)
    (asserts! (and (>= new-iv u10000) (<= new-iv u5000000)) ERR-INVALID-AMOUNT)
    (var-set implied-volatility new-iv)
    (ok true)
  )
)

;; Transfer oracle role to a new principal (owner only)
(define-public (set-oracle (new-oracle principal))
  (begin
    (try! (assert-owner))
    (var-set oracle-address new-oracle)
    (ok true)
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

(define-public (set-paused (paused bool))
  (begin
    (try! (assert-owner))
    (var-set contract-paused paused)
    (ok true)
  )
)

;; Update protocol and LP fee rates (both bounded by MAX-PROTOCOL-FEE).
;; Rates are expressed per million (e.g. u3000 = 0.3%).
(define-public (set-fees (new-protocol-fee uint) (new-lp-fee uint))
  (begin
    (try! (assert-owner))
    (asserts! (<= new-protocol-fee MAX-PROTOCOL-FEE) ERR-INVALID-FEE)
    (asserts! (<= new-lp-fee MAX-PROTOCOL-FEE) ERR-INVALID-FEE)
    (var-set protocol-fee-rate new-protocol-fee)
    (var-set lp-fee-rate new-lp-fee)
    (ok true)
  )
)

;; Sweep accumulated protocol fees to the contract owner wallet
(define-public (collect-fees)
  (begin
    (try! (assert-owner))
    (let ((fees (var-get pool-collected-fees)))
      (asserts! (> fees u0) ERR-INVALID-AMOUNT)
      (var-set pool-collected-fees u0)
      (try! (as-contract (stx-transfer? fees tx-sender CONTRACT-OWNER)))
      (ok fees)
    )
  )
)

;; ============================================================
;; LIQUIDITY PROVISION
;; ============================================================

;; Deposit uSTX into the vault and receive LP share tokens.
;; Shares are minted proportional to the current pool NAV (1:1 at bootstrap).
(define-public (deposit (amount uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (let (
      (shares      (compute-shares amount))
      (current-pos (map-get? lp-positions { provider: tx-sender }))
    )
      (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
      (var-set pool-total-liquidity (+ (var-get pool-total-liquidity) amount))
      (var-set lp-total-supply (+ (var-get lp-total-supply) shares))
      ;; Upsert LP position record
      (match current-pos
        pos
        (map-set lp-positions
          { provider: tx-sender }
          {
            shares: (+ (get shares pos) shares),
            deposited: (+ (get deposited pos) amount),
            last-deposit-block: stacks-block-height
          }
        )
        (map-set lp-positions
          { provider: tx-sender }
          {
            shares: shares,
            deposited: amount,
            last-deposit-block: stacks-block-height
          }
        )
      )
      (map-set utilization-history
        { snapshot-block: stacks-block-height }
        { ratio: (utilization-ratio) }
      )
      (ok { shares-minted: shares, total-shares: (var-get lp-total-supply) })
    )
  )
)

;; Burn LP shares to withdraw a proportional slice of pool assets.
;; Withdrawal is limited to currently unlocked (available) liquidity.
(define-public (withdraw (shares uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (> shares u0) ERR-INVALID-AMOUNT)
    (let (
      (pos (unwrap! (map-get? lp-positions { provider: tx-sender })
                    ERR-INSUFFICIENT-BALANCE))
    )
      (asserts! (>= (get shares pos) shares) ERR-INSUFFICIENT-BALANCE)
      (let (
        (redemption-amount (compute-redemption shares))
        (avail             (available-liquidity))
        (caller            tx-sender)
      )
        (asserts! (<= redemption-amount avail) ERR-POOL-INSUFFICIENT-LIQ)
        ;; Remove or shrink position
        (if (is-eq (get shares pos) shares)
          (map-delete lp-positions { provider: tx-sender })
          (map-set lp-positions
            { provider: tx-sender }
            (merge pos {
              shares: (- (get shares pos) shares),
              deposited:
                (if (>= (get deposited pos) redemption-amount)
                  (- (get deposited pos) redemption-amount)
                  u0
                )
            })
          )
        )
        (var-set pool-total-liquidity
          (if (>= (var-get pool-total-liquidity) redemption-amount)
            (- (var-get pool-total-liquidity) redemption-amount)
            u0
          )
        )
        (var-set lp-total-supply
          (if (>= (var-get lp-total-supply) shares)
            (- (var-get lp-total-supply) shares)
            u0
          )
        )
        (try! (as-contract (stx-transfer? redemption-amount tx-sender caller)))
        (ok { redeemed: redemption-amount, shares-burned: shares })
      )
    )
  )
)

;; ============================================================
;; OPTION WRITING (BUY FROM POOL)
;; ============================================================

;; Purchase a European-style option from the vault.
;; The pool is always the writer; required collateral is locked immediately.
;;
;; Parameters
;;   option-type   OPTION-TYPE-CALL (u1) or OPTION-TYPE-PUT (u2)
;;   strike-price  exercise price in USD * PRECISION
;;   expiry-block  Stacks block height at expiry
;;   notional      uSTX notional size of the option
;;   max-premium   slippage guard: max uSTX buyer is willing to pay
(define-public (buy-option
  (option-type  uint)
  (strike-price uint)
  (expiry-block uint)
  (notional     uint)
  (max-premium  uint)
)
  (begin
    (try! (assert-not-paused))
    (asserts! (or (is-eq option-type OPTION-TYPE-CALL)
                  (is-eq option-type OPTION-TYPE-PUT))
              ERR-INVALID-OPTION-TYPE)
    (asserts! (> notional u0)     ERR-INVALID-AMOUNT)
    (asserts! (> strike-price u0) ERR-INVALID-STRIKE)
    (asserts! (> expiry-block (+ stacks-block-height MIN-EXPIRY-BLOCKS))
              ERR-INVALID-EXPIRY)
    (asserts! (<= expiry-block (+ stacks-block-height MAX-EXPIRY-BLOCKS))
              ERR-INVALID-EXPIRY)
    (asserts! (price-is-fresh) ERR-PRICE-FEED-STALE)
    (let (
      (spot          (var-get btc-price-usd))
      (iv            (var-get implied-volatility))
      (blocks-left   (- expiry-block stacks-block-height))
      (raw-premium   (compute-premium notional strike-price spot iv blocks-left option-type))
      (protocol-fee  (mul-div raw-premium (var-get protocol-fee-rate) PRECISION))
      (lp-fee        (mul-div raw-premium (var-get lp-fee-rate) PRECISION))
      (total-premium (+ raw-premium protocol-fee lp-fee))
      (collateral    (compute-collateral notional strike-price spot option-type))
    )
      (asserts! (<= total-premium max-premium) ERR-SLIPPAGE-TOO-HIGH)
      (asserts! (<= collateral (available-liquidity)) ERR-POOL-INSUFFICIENT-LIQ)
      (let (
        (new-locked (+ (var-get pool-locked-collateral) collateral))
        (new-util   (mul-div new-locked PRECISION (var-get pool-total-liquidity)))
      )
        (asserts! (<= new-util MAX-UTILIZATION-RATIO) ERR-MAX-UTILIZATION)
        ;; Collect premium from buyer
        (try! (stx-transfer? total-premium tx-sender (as-contract tx-sender)))
        ;; Route fee splits
        (var-set pool-collected-fees
          (+ (var-get pool-collected-fees) protocol-fee))
        (var-set pool-total-liquidity
          (+ (var-get pool-total-liquidity) lp-fee))
        ;; Lock collateral
        (var-set pool-locked-collateral new-locked)
        ;; Register option
        (let ((option-id (var-get next-option-id)))
          (map-set options
            { option-id: option-id }
            {
              writer:       (as-contract tx-sender),
              holder:       tx-sender,
              option-type:  option-type,
              strike-price: strike-price,
              expiry-block: expiry-block,
              notional:     notional,
              collateral:   collateral,
              premium-paid: total-premium,
              status:       STATUS-ACTIVE,
              created-at:   stacks-block-height
            }
          )
          (index-option-for-holder tx-sender option-id)
          (var-set next-option-id (+ option-id u1))
          (map-set utilization-history
            { snapshot-block: stacks-block-height }
            { ratio: new-util }
          )
          (ok {
            option-id:         option-id,
            total-premium:     total-premium,
            collateral-locked: collateral,
            expiry-block:      expiry-block,
            strike-price:      strike-price,
            spot-price:        spot
          })
        )
      )
    )
  )
)

;; ============================================================
;; OPTION EXERCISE
;; ============================================================

;; Exercise an in-the-money option before expiry.
;; Only the option holder may call this.
;; Payout = min(intrinsic_value, locked_collateral).
(define-public (exercise-option (option-id uint))
  (begin
    (try! (assert-not-paused))
    (asserts! (price-is-fresh) ERR-PRICE-FEED-STALE)
    (let (
      (opt (unwrap! (map-get? options { option-id: option-id })
                    ERR-OPTION-NOT-FOUND))
    )
      (asserts! (is-eq tx-sender (get holder opt)) ERR-HOLDER-ONLY)
      (asserts! (is-eq (get status opt) STATUS-ACTIVE) ERR-ALREADY-EXERCISED)
      (asserts! (< stacks-block-height (get expiry-block opt)) ERR-OPTION-EXPIRED)
      (let (
        (spot       (var-get btc-price-usd))
        (strike     (get strike-price opt))
        (notional   (get notional opt))
        (collateral (get collateral opt))
        (otype      (get option-type opt))
        (holder     (get holder opt))
        (payout
          (if (is-eq otype OPTION-TYPE-CALL)
            (if (> spot strike) (mul-div notional (- spot strike) spot) u0)
            (if (> strike spot) (mul-div notional (- strike spot) spot) u0)
          )
        )
      )
        (asserts! (> payout u0) ERR-OPTION-NOT-EXERCISABLE)
        (let ((actual-payout (min-uint payout collateral)))
          ;; Mark exercised
          (map-set options
            { option-id: option-id }
            (merge opt { status: STATUS-EXERCISED })
          )
          ;; Release collateral lock
          (var-set pool-locked-collateral
            (if (>= (var-get pool-locked-collateral) collateral)
              (- (var-get pool-locked-collateral) collateral)
              u0
            )
          )
          ;; Pool bears the payout loss
          (var-set pool-total-liquidity
            (if (>= (var-get pool-total-liquidity) actual-payout)
              (- (var-get pool-total-liquidity) actual-payout)
              u0
            )
          )
          (try! (as-contract (stx-transfer? actual-payout tx-sender holder)))
          (ok {
            option-id:    option-id,
            payout:       actual-payout,
            spot-price:   spot,
            strike-price: strike
          })
        )
      )
    )
  )
)

;; ============================================================
;; OPTION EXPIRY / SETTLEMENT
;; ============================================================

;; Settle a single expired option and release its collateral back to the pool.
;; Can be called by anyone after the option's expiry block.
;; No payout is made -- the option expired worthless.
(define-public (settle-expired-option (option-id uint))
  (let (
    (opt (unwrap! (map-get? options { option-id: option-id })
                  ERR-OPTION-NOT-FOUND))
  )
    (asserts! (is-eq (get status opt) STATUS-ACTIVE) ERR-OPTION-ALREADY-SETTLED)
    (asserts! (>= stacks-block-height (get expiry-block opt)) ERR-OPTION-NOT-EXPIRED)
    (map-set options
      { option-id: option-id }
      (merge opt { status: STATUS-SETTLED })
    )
    (let ((collateral (get collateral opt)))
      (var-set pool-locked-collateral
        (if (>= (var-get pool-locked-collateral) collateral)
          (- (var-get pool-locked-collateral) collateral)
          u0
        )
      )
      (ok {
        option-id:           option-id,
        collateral-released: collateral,
        holder:              (get holder opt)
      })
    )
  )
)

;; Batch-settle up to 10 expired options in a single transaction.
(define-public (batch-settle (option-ids (list 10 uint)))
  (ok (map settle-single option-ids))
)

(define-private (settle-single (option-id uint))
  (match (map-get? options { option-id: option-id })
    opt
    (if (and
          (is-eq (get status opt) STATUS-ACTIVE)
          (>= stacks-block-height (get expiry-block opt))
        )
      (begin
        (map-set options
          { option-id: option-id }
          (merge opt { status: STATUS-SETTLED })
        )
        (var-set pool-locked-collateral
          (if (>= (var-get pool-locked-collateral) (get collateral opt))
            (- (var-get pool-locked-collateral) (get collateral opt))
            u0
          )
        )
        true
      )
      false
    )
    false
  )
)

;; ============================================================
;; EMERGENCY FUNCTIONS
;; ============================================================

;; Drain all contract STX to the owner as a last-resort recovery mechanism.
;; Requires the contract to be paused first.
;; WARNING: resets all pool accounting. LPs must be made whole off-chain.
(define-public (emergency-withdraw)
  (begin
    (try! (assert-owner))
    (asserts! (var-get contract-paused) ERR-NOT-AUTHORIZED)
    (let ((balance (stx-get-balance (as-contract tx-sender))))
      (asserts! (> balance u0) ERR-INVALID-AMOUNT)
      (try! (as-contract (stx-transfer? balance tx-sender CONTRACT-OWNER)))
      (var-set pool-total-liquidity u0)
      (var-set pool-locked-collateral u0)
      (var-set pool-collected-fees u0)
      (var-set lp-total-supply u0)
      (ok balance)
    )
  )
)
