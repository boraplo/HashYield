;; HashYield - AMM that tokenizes Bitcoin mining rewards as tradeable hashrate derivatives
;; Liquidity layer for miner-yield exposure against STX pairs

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-INVALID-AMOUNT        (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u102))
(define-constant ERR-POOL-NOT-FOUND        (err u103))
(define-constant ERR-POOL-ALREADY-EXISTS   (err u104))
(define-constant ERR-SLIPPAGE-TOO-HIGH     (err u105))
(define-constant ERR-ZERO-LIQUIDITY        (err u106))
(define-constant ERR-EXPIRED               (err u107))
(define-constant ERR-INVALID-HASHRATE      (err u108))
(define-constant ERR-POSITION-NOT-FOUND    (err u109))
(define-constant ERR-MATURITY-NOT-REACHED  (err u110))
(define-constant ERR-ORACLE-STALE          (err u111))
(define-constant ERR-PAUSED                (err u112))
(define-constant ERR-INVALID-FEE           (err u113))
(define-constant ERR-NO-REWARD             (err u114))

;; AMM math constants
;; Basis points denominator (10000 = 100%)
(define-constant BPS-DENOM u10000)
;; Default swap fee: 30 bps = 0.3%
(define-constant DEFAULT-SWAP-FEE u30)
;; Default protocol fee share: 20% of swap fee
(define-constant PROTOCOL-FEE-SHARE u2000)
;; Precision scalar for fixed-point arithmetic (1e8)
(define-constant PRECISION u100000000)
;; Minimum liquidity locked forever to prevent division-by-zero attacks
(define-constant MINIMUM-LIQUIDITY u1000)
;; Oracle staleness threshold in blocks (~1 hour at 10-min blocks)
(define-constant ORACLE-STALE-BLOCKS u6)
;; Maximum hashrate derivative maturity in blocks (~30 days)
(define-constant MAX-MATURITY-BLOCKS u4320)
;; Minimum hashrate derivative maturity in blocks (~1 day)
(define-constant MIN-MATURITY-BLOCKS u144)

;; ============================================================
;; SIP-010 FUNGIBLE TOKEN - hYIELD (hashrate yield token)
;; ============================================================

(define-fungible-token hYIELD)

(define-read-only (get-name)
  (ok "HashYield Token"))

(define-read-only (get-symbol)
  (ok "hYIELD"))

(define-read-only (get-decimals)
  (ok u8))

(define-read-only (get-balance (who principal))
  (ok (ft-get-balance hYIELD who)))

(define-read-only (get-total-supply)
  (ok (ft-get-supply hYIELD)))

(define-read-only (get-token-uri)
  (ok (some u"https://hashyield.finance/token-metadata.json")))

(define-public (transfer
    (amount uint)
    (sender principal)
    (recipient principal)
    (memo (optional (buff 34))))
  (begin
    (asserts! (is-eq tx-sender sender) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    (try! (ft-transfer? hYIELD amount sender recipient))
    (match memo m (begin (print m) true) true)
    (ok true)))

;; ============================================================
;; LP TOKEN - hLP (pool liquidity position token)
;; ============================================================

(define-fungible-token hLP)

;; ============================================================
;; DATA MAPS & VARS
;; ============================================================

;; Global pause flag
(define-data-var contract-paused bool false)

;; Accumulated protocol fees (in STX micro-units)
(define-data-var protocol-fees-stx uint u0)

;; Accumulated protocol fees (in hYIELD units)
(define-data-var protocol-fees-hyield uint u0)

;; Total STX in the AMM pool reserve
(define-data-var pool-reserve-stx uint u0)

;; Total hYIELD in the AMM pool reserve
(define-data-var pool-reserve-hyield uint u0)

;; Total LP tokens outstanding
(define-data-var lp-total-supply uint u0)

;; Current swap fee in basis points
(define-data-var swap-fee-bps uint DEFAULT-SWAP-FEE)

;; Oracle: BTC network hashrate in EH/s (exahashes per second), scaled by PRECISION
(define-data-var oracle-hashrate uint u0)

;; Oracle: BTC block reward in satoshis (scaled by PRECISION)
(define-data-var oracle-block-reward uint u625000000) ;; 6.25 BTC default

;; Block at which oracle data was last updated
(define-data-var oracle-last-update uint u0)

;; Oracle operator principal
(define-data-var oracle-operator principal CONTRACT-OWNER)

;; Hashrate derivative: represents a right to claim yield proportional
;; to a notional hashrate over a defined block window
(define-map hashrate-derivatives
  { id: uint }
  {
    owner: principal,
    notional-hashrate: uint,   ;; in TH/s scaled by PRECISION
    strike-reward: uint,       ;; expected block reward at issuance (satoshis * PRECISION)
    issue-block: uint,
    maturity-block: uint,
    hyield-locked: uint,       ;; hYIELD tokens locked as collateral
    settled: bool
  })

;; Next derivative ID counter
(define-data-var next-derivative-id uint u1)

;; Miner positions: track total notional hashrate per miner
(define-map miner-positions
  { miner: principal }
  {
    total-notional: uint,
    open-derivative-count: uint,
    total-hyield-deposited: uint
  })

;; Yield accrual: tracks accumulated yield claimable by LP providers
;; per LP token unit (scaled by PRECISION)
(define-data-var yield-per-lp uint u0)

;; Tracks how much yield-per-lp each LP has already claimed
(define-map lp-yield-debt
  { provider: principal }
  { debt: uint })

;; ============================================================
;; ACCESS CONTROL
;; ============================================================

(define-read-only (is-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-read-only (is-oracle-operator)
  (is-eq tx-sender (var-get oracle-operator)))

(define-private (assert-not-paused)
  (ok (asserts! (not (var-get contract-paused)) ERR-PAUSED)))

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok true)))

(define-public (set-swap-fee (fee-bps uint))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= fee-bps u500) ERR-INVALID-FEE) ;; max 5%
    (var-set swap-fee-bps fee-bps)
    (ok true)))

(define-public (set-oracle-operator (new-operator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (var-set oracle-operator new-operator)
    (ok true)))

(define-public (withdraw-protocol-fees (recipient principal))
  (let (
    (stx-fees   (var-get protocol-fees-stx))
    (yield-fees (var-get protocol-fees-hyield))
  )
    (asserts! (is-owner) ERR-NOT-AUTHORIZED)
    (asserts! (or (> stx-fees u0) (> yield-fees u0)) ERR-NO-REWARD)
    (var-set protocol-fees-stx u0)
    (var-set protocol-fees-hyield u0)
    (if (> stx-fees u0)
      (try! (stx-transfer? stx-fees (as-contract tx-sender) recipient))
      true)
    (if (> yield-fees u0)
      (try! (ft-transfer? hYIELD yield-fees (as-contract tx-sender) recipient))
      true)
    (ok { stx-withdrawn: stx-fees, hyield-withdrawn: yield-fees })))

;; ============================================================
;; ORACLE
;; ============================================================

;; Update the BTC network hashrate and block reward oracle data.
;; In production this would be called by a trusted Chainlink-style oracle
;; or a multi-sig committee verifying on-chain PoW difficulty.
(define-public (update-oracle
    (hashrate uint)
    (block-reward uint))
  (begin
    (asserts! (is-oracle-operator) ERR-NOT-AUTHORIZED)
    (asserts! (> hashrate u0) ERR-INVALID-HASHRATE)
    (asserts! (> block-reward u0) ERR-INVALID-AMOUNT)
    (var-set oracle-hashrate hashrate)
    (var-set oracle-block-reward block-reward)
    (var-set oracle-last-update stacks-block-height)
    (print {
      event: "oracle-updated",
      hashrate: hashrate,
      block-reward: block-reward,
      block: stacks-block-height
    })
    (ok true)))

(define-read-only (get-oracle-data)
  (ok {
    hashrate: (var-get oracle-hashrate),
    block-reward: (var-get oracle-block-reward),
    last-update: (var-get oracle-last-update),
    is-fresh: (<= (- stacks-block-height (var-get oracle-last-update)) ORACLE-STALE-BLOCKS)
  }))

(define-private (assert-oracle-fresh)
  (ok (asserts!
    (and
      (> (var-get oracle-last-update) u0)
      (<= (- stacks-block-height (var-get oracle-last-update)) ORACLE-STALE-BLOCKS))
    ERR-ORACLE-STALE)))

;; ============================================================
;; hYIELD TOKEN MINTING
;; hYIELD represents 1 TH/s of hashrate exposure for 1 block
;; ============================================================

;; Mint hYIELD tokens by depositing STX as collateral.
;; The exchange rate is derived from the current oracle hashrate and reward data.
;; mint-rate: hYIELD per STX = (oracle-block-reward / oracle-hashrate) * scaling
(define-public (mint-hyield (stx-amount uint))
  (let (
    (hashrate    (var-get oracle-hashrate))
    (block-reward (var-get oracle-block-reward))
    ;; yield-rate = block-reward * PRECISION / hashrate  (satoshis per TH/s per block)
    (yield-rate  (/ (* block-reward PRECISION) hashrate))
    ;; hyield-out = stx-amount * PRECISION / yield-rate
    ;; This gives units of TH/s-blocks per STX deposited
    (hyield-out  (/ (* stx-amount PRECISION) yield-rate))
    (proto-fee   (/ (* stx-amount PROTOCOL-FEE-SHARE) BPS-DENOM))
    (net-stx     (- stx-amount proto-fee))
  )
    (try! (assert-not-paused))
    (try! (assert-oracle-fresh))
    (asserts! (> stx-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (> hyield-out u0) ERR-INVALID-AMOUNT)
    ;; Transfer STX collateral to contract
    (try! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)))
    ;; Accrue protocol fee
    (var-set protocol-fees-stx (+ (var-get protocol-fees-stx) proto-fee))
    ;; Add net STX to pool reserve
    (var-set pool-reserve-stx (+ (var-get pool-reserve-stx) net-stx))
    ;; Mint hYIELD to caller
    (try! (ft-mint? hYIELD hyield-out tx-sender))
    (print {
      event: "mint-hyield",
      minter: tx-sender,
      stx-deposited: stx-amount,
      hyield-minted: hyield-out,
      block: stacks-block-height
    })
    (ok { hyield-minted: hyield-out, stx-deposited: stx-amount })))

;; Burn hYIELD tokens to redeem underlying STX value
(define-public (burn-hyield (hyield-amount uint))
  (let (
    (hashrate     (var-get oracle-hashrate))
    (block-reward (var-get oracle-block-reward))
    (yield-rate   (/ (* block-reward PRECISION) hashrate))
    ;; stx-out = hyield-amount * yield-rate / PRECISION
    (stx-out      (/ (* hyield-amount yield-rate) PRECISION))
    (proto-fee    (/ (* stx-out PROTOCOL-FEE-SHARE) BPS-DENOM))
    (net-stx-out  (- stx-out proto-fee))
    (reserve-stx  (var-get pool-reserve-stx))
  )
    (try! (assert-not-paused))
    (try! (assert-oracle-fresh))
    (asserts! (> hyield-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (ft-get-balance hYIELD tx-sender) hyield-amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (>= reserve-stx net-stx-out) ERR-INSUFFICIENT-BALANCE)
    ;; Burn hYIELD
    (try! (ft-burn? hYIELD hyield-amount tx-sender))
    ;; Deduct from reserve and accrue fee
    (var-set pool-reserve-stx (- reserve-stx net-stx-out))
    (var-set protocol-fees-stx (+ (var-get protocol-fees-stx) proto-fee))
    ;; Return STX to caller
    (try! (as-contract (stx-transfer? net-stx-out tx-sender tx-sender)))
    (print {
      event: "burn-hyield",
      burner: tx-sender,
      hyield-burned: hyield-amount,
      stx-returned: net-stx-out,
      block: stacks-block-height
    })
    (ok { stx-returned: net-stx-out, hyield-burned: hyield-amount })))

;; ============================================================
;; AMM LIQUIDITY POOL (constant-product x*y=k)
;; Pool: STX <-> hYIELD
;; ============================================================

(define-read-only (get-pool-state)
  (ok {
    reserve-stx:    (var-get pool-reserve-stx),
    reserve-hyield: (var-get pool-reserve-hyield),
    lp-supply:      (var-get lp-total-supply),
    swap-fee-bps:   (var-get swap-fee-bps),
    yield-per-lp:   (var-get yield-per-lp)
  }))

;; Compute sqrt via Babylonian method for initial LP token issuance
(define-private (sqrt-uint (n uint))
  (if (is-eq n u0)
    u0
    (let (
      (x0 n)
      (x1 (/ (+ x0 u1) u2))
      (x2 (/ (+ x1 (/ n x1)) u2))
      (x3 (/ (+ x2 (/ n x2)) u2))
      (x4 (/ (+ x3 (/ n x3)) u2))
      (x5 (/ (+ x4 (/ n x4)) u2))
      (x6 (/ (+ x5 (/ n x5)) u2))
      (x7 (/ (+ x6 (/ n x6)) u2))
      (x8 (/ (+ x7 (/ n x7)) u2))
    )
      ;; Return the last estimate (sufficient for our magnitudes)
      x8)))

;; Add liquidity to the STX/hYIELD pool
(define-public (add-liquidity
    (stx-amount uint)
    (hyield-amount uint)
    (min-lp-out uint))
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
    (lp-supply      (var-get lp-total-supply))
    (lp-minted
      (if (is-eq lp-supply u0)
        ;; Initial deposit: LP = sqrt(stx * hyield) - MINIMUM_LIQUIDITY
        (let ((initial-lp (sqrt-uint (* stx-amount hyield-amount))))
          (asserts! (> initial-lp MINIMUM-LIQUIDITY) ERR-ZERO-LIQUIDITY)
          (- initial-lp MINIMUM-LIQUIDITY))
        ;; Subsequent deposits: LP proportional to smaller side
        (let (
          (lp-from-stx    (/ (* stx-amount lp-supply) reserve-stx))
          (lp-from-hyield (/ (* hyield-amount lp-supply) reserve-hyield))
        )
          (if (<= lp-from-stx lp-from-hyield) lp-from-stx lp-from-hyield))))
  )
    (try! (assert-not-paused))
    (asserts! (> stx-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (> hyield-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= lp-minted min-lp-out) ERR-SLIPPAGE-TOO-HIGH)
    ;; Settle pending yield for caller before changing LP balance
    (try! (settle-yield-for tx-sender))
    ;; Transfer tokens into contract
    (try! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)))
    (try! (ft-transfer? hYIELD hyield-amount tx-sender (as-contract tx-sender)))
    ;; Update reserves
    (var-set pool-reserve-stx    (+ reserve-stx stx-amount))
    (var-set pool-reserve-hyield (+ reserve-hyield hyield-amount))
    ;; Mint LP tokens (lock MINIMUM_LIQUIDITY on first deposit)
    (if (is-eq lp-supply u0)
      (begin
        (try! (ft-mint? hLP MINIMUM-LIQUIDITY (as-contract tx-sender)))
        (var-set lp-total-supply (+ lp-supply MINIMUM-LIQUIDITY)))
      true)
    (try! (ft-mint? hLP lp-minted tx-sender))
    (var-set lp-total-supply (+ (var-get lp-total-supply) lp-minted))
    ;; Update yield debt baseline for new LP amount
    (map-set lp-yield-debt { provider: tx-sender }
      { debt: (* (ft-get-balance hLP tx-sender) (var-get yield-per-lp)) })
    (print {
      event: "add-liquidity",
      provider: tx-sender,
      stx-deposited: stx-amount,
      hyield-deposited: hyield-amount,
      lp-minted: lp-minted,
      block: stacks-block-height
    })
    (ok { lp-minted: lp-minted })))

;; Remove liquidity from the STX/hYIELD pool
(define-public (remove-liquidity
    (lp-amount uint)
    (min-stx-out uint)
    (min-hyield-out uint))
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
    (lp-supply      (var-get lp-total-supply))
    (stx-out    (/ (* lp-amount reserve-stx) lp-supply))
    (hyield-out (/ (* lp-amount reserve-hyield) lp-supply))
  )
    (try! (assert-not-paused))
    (asserts! (> lp-amount u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (ft-get-balance hLP tx-sender) lp-amount) ERR-INSUFFICIENT-BALANCE)
    (asserts! (>= stx-out min-stx-out) ERR-SLIPPAGE-TOO-HIGH)
    (asserts! (>= hyield-out min-hyield-out) ERR-SLIPPAGE-TOO-HIGH)
    ;; Claim pending yield before removing
    (try! (claim-yield))
    ;; Burn LP tokens
    (try! (ft-burn? hLP lp-amount tx-sender))
    (var-set lp-total-supply (- lp-supply lp-amount))
    ;; Update reserves
    (var-set pool-reserve-stx    (- reserve-stx stx-out))
    (var-set pool-reserve-hyield (- reserve-hyield hyield-out))
    ;; Transfer tokens out
    (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))
    (try! (as-contract (ft-transfer? hYIELD hyield-out tx-sender tx-sender)))
    ;; Reset yield debt
    (map-set lp-yield-debt { provider: tx-sender }
      { debt: (* (ft-get-balance hLP tx-sender) (var-get yield-per-lp)) })
    (print {
      event: "remove-liquidity",
      provider: tx-sender,
      stx-received: stx-out,
      hyield-received: hyield-out,
      lp-burned: lp-amount,
      block: stacks-block-height
    })
    (ok { stx-out: stx-out, hyield-out: hyield-out })))

;; ============================================================
;; AMM SWAP
;; ============================================================

;; Get output amount for a swap (constant-product formula with fee)
(define-read-only (get-swap-quote
    (amount-in uint)
    (is-stx-in bool))
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
    (fee-bps        (var-get swap-fee-bps))
    (amount-in-with-fee (/ (* amount-in (- BPS-DENOM fee-bps)) BPS-DENOM))
    (reserve-in  (if is-stx-in reserve-stx reserve-hyield))
    (reserve-out (if is-stx-in reserve-hyield reserve-stx))
    (amount-out  (/
      (* amount-in-with-fee reserve-out)
      (+ reserve-in amount-in-with-fee)))
  )
    (ok {
      amount-in:  amount-in,
      amount-out: amount-out,
      fee:        (- amount-in amount-in-with-fee),
      price-impact-bps: (/
        (* amount-in-with-fee BPS-DENOM)
        (+ reserve-in amount-in-with-fee))
    })))

;; Swap STX for hYIELD
(define-public (swap-stx-for-hyield
    (stx-in uint)
    (min-hyield-out uint)
    (deadline uint))
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
    (fee-bps        (var-get swap-fee-bps))
    (fee-stx        (/ (* stx-in fee-bps) BPS-DENOM))
    (proto-cut      (/ (* fee-stx PROTOCOL-FEE-SHARE) BPS-DENOM))
    (lp-fee-stx     (- fee-stx proto-cut))
    (amount-in-net  (/ (* stx-in (- BPS-DENOM fee-bps)) BPS-DENOM))
    (hyield-out     (/
      (* amount-in-net reserve-hyield)
      (+ reserve-stx amount-in-net)))
    (new-reserve-stx    (+ reserve-stx stx-in))
    (new-reserve-hyield (- reserve-hyield hyield-out))
  )
    (try! (assert-not-paused))
    (asserts! (> stx-in u0) ERR-INVALID-AMOUNT)
    (asserts! (<= stacks-block-height deadline) ERR-EXPIRED)
    (asserts! (>= hyield-out min-hyield-out) ERR-SLIPPAGE-TOO-HIGH)
    (asserts! (> reserve-hyield hyield-out) ERR-ZERO-LIQUIDITY)
    ;; Transfer STX in
    (try! (stx-transfer? stx-in tx-sender (as-contract tx-sender)))
    ;; Update reserves
    (var-set pool-reserve-stx    new-reserve-stx)
    (var-set pool-reserve-hyield new-reserve-hyield)
    ;; Accrue protocol fee
    (var-set protocol-fees-stx (+ (var-get protocol-fees-stx) proto-cut))
    ;; Distribute LP fee as yield
    (accrue-lp-yield-stx lp-fee-stx)
    ;; Transfer hYIELD out
    (try! (as-contract (ft-transfer? hYIELD hyield-out tx-sender tx-sender)))
    (print {
      event: "swap-stx-for-hyield",
      trader: tx-sender,
      stx-in: stx-in,
      hyield-out: hyield-out,
      fee-stx: fee-stx,
      block: stacks-block-height
    })
    (ok { hyield-out: hyield-out, fee-paid: fee-stx })))

;; Swap hYIELD for STX
(define-public (swap-hyield-for-stx
    (hyield-in uint)
    (min-stx-out uint)
    (deadline uint))
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
    (fee-bps        (var-get swap-fee-bps))
    (fee-hyield     (/ (* hyield-in fee-bps) BPS-DENOM))
    (proto-cut      (/ (* fee-hyield PROTOCOL-FEE-SHARE) BPS-DENOM))
    (lp-fee-hyield  (- fee-hyield proto-cut))
    (amount-in-net  (/ (* hyield-in (- BPS-DENOM fee-bps)) BPS-DENOM))
    (stx-out        (/
      (* amount-in-net reserve-stx)
      (+ reserve-hyield amount-in-net)))
    (new-reserve-hyield (+ reserve-hyield hyield-in))
    (new-reserve-stx    (- reserve-stx stx-out))
  )
    (try! (assert-not-paused))
    (asserts! (> hyield-in u0) ERR-INVALID-AMOUNT)
    (asserts! (<= stacks-block-height deadline) ERR-EXPIRED)
    (asserts! (>= stx-out min-stx-out) ERR-SLIPPAGE-TOO-HIGH)
    (asserts! (> reserve-stx stx-out) ERR-ZERO-LIQUIDITY)
    ;; Transfer hYIELD in
    (try! (ft-transfer? hYIELD hyield-in tx-sender (as-contract tx-sender)))
    ;; Update reserves
    (var-set pool-reserve-stx    new-reserve-stx)
    (var-set pool-reserve-hyield new-reserve-hyield)
    ;; Accrue protocol fee
    (var-set protocol-fees-hyield (+ (var-get protocol-fees-hyield) proto-cut))
    ;; Distribute LP fee as yield
    (accrue-lp-yield-hyield lp-fee-hyield)
    ;; Transfer STX out
    (try! (as-contract (stx-transfer? stx-out tx-sender tx-sender)))
    (print {
      event: "swap-hyield-for-stx",
      trader: tx-sender,
      hyield-in: hyield-in,
      stx-out: stx-out,
      fee-hyield: fee-hyield,
      block: stacks-block-height
    })
    (ok { stx-out: stx-out, fee-paid: fee-hyield })))

;; ============================================================
;; LP YIELD DISTRIBUTION
;; ============================================================

;; Accrue STX swap fees as yield to LP token holders (via yield-per-lp)
(define-private (accrue-lp-yield-stx (stx-fee uint))
  (let (
    (lp-supply (var-get lp-total-supply))
  )
    (if (> lp-supply u0)
      (begin
        ;; Convert STX fee to hYIELD-denominated yield-per-lp increment
        ;; We store yield in STX-equivalent; scale by PRECISION per LP unit
        (var-set yield-per-lp
          (+ (var-get yield-per-lp) (/ (* stx-fee PRECISION) lp-supply)))
        true)
      true)))

;; Accrue hYIELD swap fees as yield to LP token holders
(define-private (accrue-lp-yield-hyield (hyield-fee uint))
  (let (
    (lp-supply  (var-get lp-total-supply))
    (hashrate   (var-get oracle-hashrate))
    (blk-reward (var-get oracle-block-reward))
    ;; Convert hYIELD fee to STX equivalent for unified yield accounting
    (yield-rate (if (> hashrate u0) (/ (* blk-reward PRECISION) hashrate) PRECISION))
    (stx-equiv  (/ (* hyield-fee yield-rate) PRECISION))
  )
    (if (> lp-supply u0)
      (begin
        (var-set yield-per-lp
          (+ (var-get yield-per-lp) (/ (* stx-equiv PRECISION) lp-supply)))
        true)
      true)))

;; Compute pending yield for an LP address
(define-read-only (get-pending-yield (provider principal))
  (let (
    (lp-bal  (ft-get-balance hLP provider))
    (debt    (default-to { debt: u0 } (map-get? lp-yield-debt { provider: provider })))
    (earned  (* lp-bal (var-get yield-per-lp)))
    (owed    (if (> earned (get debt debt)) (- earned (get debt debt)) u0))
  )
    (ok { pending-stx-yield: (/ owed PRECISION) })))

;; Internal: settle yield for a given principal (called before LP balance changes)
(define-private (settle-yield-for (provider principal))
  (let (
    (lp-bal (ft-get-balance hLP provider))
    (debt   (default-to { debt: u0 } (map-get? lp-yield-debt { provider: provider })))
    (earned (* lp-bal (var-get yield-per-lp)))
    (owed   (if (> earned (get debt debt)) (- earned (get debt debt)) u0))
    (stx-yield (/ owed PRECISION))
  )
    (if (and (> stx-yield u0) (>= (var-get pool-reserve-stx) stx-yield))
      (begin
        (var-set pool-reserve-stx (- (var-get pool-reserve-stx) stx-yield))
        (try! (as-contract (stx-transfer? stx-yield tx-sender provider)))
        (map-set lp-yield-debt { provider: provider }
          { debt: (* lp-bal (var-get yield-per-lp)) })
        (ok stx-yield))
      (begin
        (map-set lp-yield-debt { provider: provider }
          { debt: (* lp-bal (var-get yield-per-lp)) })
        (ok u0)))))

;; Public: claim accrued LP swap fee yield
(define-public (claim-yield)
  (begin
    (try! (assert-not-paused))
    (let ((claimed (try! (settle-yield-for tx-sender))))
      (print {
        event: "claim-yield",
        provider: tx-sender,
        stx-claimed: claimed,
        block: stacks-block-height
      })
      (ok { stx-claimed: claimed }))))

;; ============================================================
;; HASHRATE DERIVATIVES
;; ============================================================

;; Issue a hashrate derivative.
;; A derivative represents exposure to `notional-hashrate` TH/s of mining yield
;; over a window from issuance to maturity.
;; The caller locks hYIELD as collateral.
;;
;; Settlement value = notional-hashrate * actual-block-reward * blocks / network-hashrate
;; Profit/loss is the difference from the strike reward baked in at issuance.
(define-public (issue-derivative
    (notional-hashrate uint)
    (maturity-blocks uint)
    (hyield-collateral uint))
  (let (
    (derivative-id  (var-get next-derivative-id))
    (issue-block    stacks-block-height)
    (maturity-block (+ stacks-block-height maturity-blocks))
    (strike-reward  (var-get oracle-block-reward))
    (pos            (default-to
      { total-notional: u0, open-derivative-count: u0, total-hyield-deposited: u0 }
      (map-get? miner-positions { miner: tx-sender })))
  )
    (try! (assert-not-paused))
    (try! (assert-oracle-fresh))
    (asserts! (> notional-hashrate u0) ERR-INVALID-HASHRATE)
    (asserts! (>= maturity-blocks MIN-MATURITY-BLOCKS) ERR-INVALID-AMOUNT)
    (asserts! (<= maturity-blocks MAX-MATURITY-BLOCKS) ERR-INVALID-AMOUNT)
    (asserts! (> hyield-collateral u0) ERR-INVALID-AMOUNT)
    (asserts! (>= (ft-get-balance hYIELD tx-sender) hyield-collateral) ERR-INSUFFICIENT-BALANCE)
    ;; Lock hYIELD collateral in contract
    (try! (ft-transfer? hYIELD hyield-collateral tx-sender (as-contract tx-sender)))
    ;; Record derivative
    (map-set hashrate-derivatives { id: derivative-id }
      {
        owner: tx-sender,
        notional-hashrate: notional-hashrate,
        strike-reward: strike-reward,
        issue-block: issue-block,
        maturity-block: maturity-block,
        hyield-locked: hyield-collateral,
        settled: false
      })
    ;; Update miner position
    (map-set miner-positions { miner: tx-sender }
      {
        total-notional: (+ (get total-notional pos) notional-hashrate),
        open-derivative-count: (+ (get open-derivative-count pos) u1),
        total-hyield-deposited: (+ (get total-hyield-deposited pos) hyield-collateral)
      })
    (var-set next-derivative-id (+ derivative-id u1))
    (print {
      event: "derivative-issued",
      id: derivative-id,
      owner: tx-sender,
      notional-hashrate: notional-hashrate,
      strike-reward: strike-reward,
      maturity-block: maturity-block,
      hyield-locked: hyield-collateral,
      block: stacks-block-height
    })
    (ok { derivative-id: derivative-id, maturity-block: maturity-block })))

;; Settle a matured hashrate derivative.
;; At maturity, the settlement computes:
;;   expected-yield = notional-hashrate * strike-reward * blocks / network-hashrate-at-issuance
;;   actual-yield   = notional-hashrate * current-block-reward * blocks / current-hashrate
;;   pnl-ratio      = actual-yield / expected-yield
;; If actual > expected the holder profits (extra hYIELD released).
;; If actual < expected the collateral is partially clawed back to the pool.
(define-public (settle-derivative (derivative-id uint))
  (let (
    (deriv (unwrap! (map-get? hashrate-derivatives { id: derivative-id }) ERR-POSITION-NOT-FOUND))
    (current-hashrate     (var-get oracle-hashrate))
    (current-block-reward (var-get oracle-block-reward))
    (notional   (get notional-hashrate deriv))
    (strike     (get strike-reward deriv))
    (locked     (get hyield-locked deriv))
    (blocks     (- (get maturity-block deriv) (get issue-block deriv)))
    ;; pnl-bps = current-block-reward * BPS-DENOM / strike
    ;; > BPS-DENOM means profit, < BPS-DENOM means loss
    (pnl-bps    (if (> strike u0) (/ (* current-block-reward BPS-DENOM) strike) BPS-DENOM))
    ;; Adjust collateral by pnl ratio, capped at 2x and floored at 0
    (adj-locked (/ (* locked pnl-bps) BPS-DENOM))
    (payout     (if (> adj-locked (* locked u2)) (* locked u2) adj-locked))
    (owner      (get owner deriv))
    (pos        (default-to
      { total-notional: u0, open-derivative-count: u0, total-hyield-deposited: u0 }
      (map-get? miner-positions { miner: owner })))
  )
    (try! (assert-not-paused))
    (try! (assert-oracle-fresh))
    (asserts! (is-eq tx-sender owner) ERR-NOT-AUTHORIZED)
    (asserts! (not (get settled deriv)) ERR-POSITION-NOT-FOUND)
    (asserts! (>= stacks-block-height (get maturity-block deriv)) ERR-MATURITY-NOT-REACHED)
    ;; Mark settled
    (map-set hashrate-derivatives { id: derivative-id }
      (merge deriv { settled: true }))
    ;; Update miner position
    (map-set miner-positions { miner: owner }
      {
        total-notional: (if (>= (get total-notional pos) notional)
          (- (get total-notional pos) notional) u0),
        open-derivative-count: (if (> (get open-derivative-count pos) u0)
          (- (get open-derivative-count pos) u1) u0),
        total-hyield-deposited: (if (>= (get total-hyield-deposited pos) locked)
          (- (get total-hyield-deposited pos) locked) u0)
      })
    ;; Transfer payout from contract to owner
    ;; If payout > locked, mint the difference; if less, burn the shortfall
    (if (>= payout locked)
      (begin
        ;; Release original collateral
        (try! (as-contract (ft-transfer? hYIELD locked tx-sender owner)))
        ;; Mint profit portion
        (let ((profit (- payout locked)))
          (if (> profit u0)
            (try! (ft-mint? hYIELD profit owner))
            true)))
      (begin
        ;; Release reduced collateral (partial loss)
        (if (> payout u0)
          (try! (as-contract (ft-transfer? hYIELD payout tx-sender owner)))
          true)
        ;; Burn the clawed-back portion
        (let ((loss (- locked payout)))
          (if (> loss u0)
            (try! (as-contract (ft-burn? hYIELD loss tx-sender)))
            true))))
    (print {
      event: "derivative-settled",
      id: derivative-id,
      owner: owner,
      locked-collateral: locked,
      payout: payout,
      pnl-bps: pnl-bps,
      block: stacks-block-height
    })
    (ok {
      derivative-id: derivative-id,
      payout: payout,
      pnl-bps: pnl-bps,
      profit-or-loss: (if (>= payout locked) (- payout locked) u0)
    })))

;; Transfer derivative ownership (OTC transfer)
(define-public (transfer-derivative (derivative-id uint) (new-owner principal))
  (let (
    (deriv (unwrap! (map-get? hashrate-derivatives { id: derivative-id }) ERR-POSITION-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get owner deriv)) ERR-NOT-AUTHORIZED)
    (asserts! (not (get settled deriv)) ERR-POSITION-NOT-FOUND)
    (map-set hashrate-derivatives { id: derivative-id }
      (merge deriv { owner: new-owner }))
    (print {
      event: "derivative-transferred",
      id: derivative-id,
      from: tx-sender,
      to: new-owner,
      block: stacks-block-height
    })
    (ok true)))

;; ============================================================
;; READ-ONLY QUERIES
;; ============================================================

(define-read-only (get-derivative (derivative-id uint))
  (ok (map-get? hashrate-derivatives { id: derivative-id })))

(define-read-only (get-miner-position (miner principal))
  (ok (map-get? miner-positions { miner: miner })))

(define-read-only (get-lp-position (provider principal))
  (ok {
    lp-balance: (ft-get-balance hLP provider),
    pending-yield: (unwrap-panic (get-pending-yield provider))
  }))

(define-read-only (get-hyield-price-in-stx)
  (let (
    (reserve-stx    (var-get pool-reserve-stx))
    (reserve-hyield (var-get pool-reserve-hyield))
  )
    (if (and (> reserve-stx u0) (> reserve-hyield u0))
      (ok (/ (* reserve-stx PRECISION) reserve-hyield))
      (ok u0))))

(define-read-only (get-contract-info)
  (ok {
    paused:               (var-get contract-paused),
    swap-fee-bps:         (var-get swap-fee-bps),
    lp-total-supply:      (var-get lp-total-supply),
    reserve-stx:          (var-get pool-reserve-stx),
    reserve-hyield:       (var-get pool-reserve-hyield),
    hyield-total-supply:  (ft-get-supply hYIELD),
    oracle-hashrate:      (var-get oracle-hashrate),
    oracle-block-reward:  (var-get oracle-block-reward),
    oracle-last-update:   (var-get oracle-last-update),
    next-derivative-id:   (var-get next-derivative-id),
    protocol-fees-stx:    (var-get protocol-fees-stx),
    protocol-fees-hyield: (var-get protocol-fees-hyield)
  }))
