# Holdfast — Pitch Script (`pitch-script.md`)

> Spoken script and transitions for the deck described in [`pitch.md`](pitch.md). Slide content, visuals and evidence live there; this file is what you *say*.
> Target: about 6 min 30 s. Don't read it verbatim; use it to rehearse. Times below match the budget in `pitch.md` §2.

---

## Slide 1 — Project Introduction  ·  0:15

**Say**

"Hi, we're [team]. Holdfast is a liquidity protocol for Uniswap v4 built around one sentence: curators get paid only when they beat the position they were handed. A holdfast is the anchor that keeps a kelp plant from drifting. That's what we wanted for liquidity: something that holds, with someone accountable for it." *(Only use the holdfast metaphor if you like it; cut it if short on time. It is not in the repo docs.)*

**Transition**

"Let me show you the whole idea in thirty seconds, and then why it needs to exist."

---

## Slide 2 — Project Overview  ·  0:25

**Say**

"Here is the whole product. One Uniswap pool, but only our vault can put liquidity in it. Next to the vault's real position we keep a tiny untouched position, the benchmark, in the same pool, earning from the same trades. At the end of each period we compare. If the curator beat doing nothing, they earn a fee on the excess only. If they lost to doing nothing, their own money pays the depositors back. That is the product: the manager's pay is tied to the difference they made."

**Transition**

"To see why this matters, look at how managers get paid today."

---

## Slide 3 — Problem Statement  ·  0:50

**Say**

"If you provide liquidity on Uniswap v3 or v4, you pick a price range. When price leaves it, you stop earning. So most people hand the job to a manager. The going rate is ten to twenty percent of the fees. Notice what it's charged on: gross fees. Not on whether the manager helped you.

That matters because the most active strategy generates the most fees and the most fee charges, even when constantly re-centring locks in losses. The manager's incentive and your outcome are separated. The category is not tiny: Blockworks puts Uniswap TVL around two point two billion dollars, a third of it on v4. And a 2021 study of seventeen v3 pools found about half of LPs ended up negative against holding. That study was funded by a competing AMM, so take it as a signal, not gospel.

Finally, whoever's fault the loss is, you eat it. There is no way to say 'I'll take market risk but not manager risk.' That's the gap Holdfast fills."

*(Presenter note: we have a replay claim of $13.08 fees per $100 but −$3.19 net for a re-centre-on-every-exit rule vs +$3.05 untouched. It is **unverified** in the repo. Only mention it if you label it illustrative. This script deliberately does not rely on it.)*

**Transition**

"So the question is: how do you pay a manager for what they actually add?"

---

## Slide 4 — Solution  ·  0:35

**Say**

"First, the benchmark. Because it lives in the same pool, there's no off-chain model to argue about: the pool itself records what doing nothing would have earned. And because its range comes from the oracle price and a width fixed at deployment, the curator can't give themselves an easy test.

Second, the fee. It's only on the excess, it sits in escrow for a period, and the curator posts a bond. Lose to the benchmark and the escrow is clawed back, then the bond pays depositors.

Third, tranches. Depositors choose: StableLP gets a capped, paid-first return and absorbs losses last; ActiveLP takes the upside and absorbs losses first. The curator is graded on skill only; market risk is shared by the tranches in the order you pick. Every loss has a named owner."

**Transition**

"Here is what happens, step by step, in one period."

---

## Slide 5 — How It Works  ·  0:50

**Say**

"A depositor chooses a tranche and requests a deposit. The curator's only lever is choosing a range; they cannot choose the benchmark and cannot move funds out. When the period's clock runs out, the first trade afterwards triggers a snapshot in the hook. That ordering is important: we freeze the values before that trade's fees are counted, so the grade is clean. If no trade comes, anyone can settle and the vault freezes things itself.

Then settlement runs in a fixed order: grade the curator, apply escrow or bond, run the waterfall between tranches, process withdrawals and deposits at one price, re-centre the benchmark on the oracle price, and start the next period. Because deposits and withdrawals are batched per epoch and priced after the waterfall, nobody can enter or leave at a stale price."

**Transition**

"Now, how it is built on Uniswap v4."

---

## Slide 6 — Technical Implementation  ·  0:45

**Say**

"Holdfast is a hook in a meaningful sense: the measurement happens inside the pool. Gating liquidity and rejecting donations make the pool curated and keep the benchmark honest, since otherwise anyone could donate fees to it. The position salt is the core trick: two positions, one owner, same pool, same fee growth, so they differ only by range.

Two decisions I'd highlight. First, swaps can never be bricked by us: the hook does constant-time work, oracle failure never reverts a swap, and gas is capped. Second, the vault can't swap against itself in its own pool because it just removed that liquidity, so rebalancing trades route through a configured reference pool inside the same unlock, using flash accounting so the whole thing nets to zero atomically. We deliberately don't use BeforeSwapDelta: we don't want to touch traders' prices."

**Transition**

"Does it work? Here's the evidence."

---

## Slide 7 — Test Coverage and Implementation Proof  ·  0:40

**Say**

"We ran the full suite today: forty-five suites, five hundred seventy-eight tests, zero failures. What matters is what they prove. The security folder has one test file per threat in our threat model. The invariant suites throw random deposits, rebalances, swaps, time jumps and settlements at the protocol and assert, among other things, that the books always reconcile, that nobody but the vault ever provides liquidity, that donations never succeed, and that swaps never revert.

We also deployed to Unichain Sepolia, got Sourcify full matches on all thirteen contracts, and ran three scenarios on-chain. To be straight about scope: this is a testnet demo with mock tokens and a mock oracle, there are no fork tests yet, and our hardening milestone isn't complete. We'd rather show you exactly what's proven."

**Transition**

"Let me show how the pieces fit together."

---

## Slide 8 — System Architecture & Schematic Design  ·  0:40

**Say**

"The pool manager holds everything. Inside it, the vault owns two positions distinguished by salt, and also holds all idle balances, queues, escrow and bond as ERC-6909 claims. Only the vault moves value. The flows book and the curator book compute and record, but never hold tokens, and the vault re-checks that the books agree before any change commits. The settlement engine is stateless; it only calculates. This split is partly a safety choice and partly forced: the vault is thirteen bytes from the contract size limit, so we pushed logic out and documented why. The hook is intentionally thin: it runs on every swap so it does constant-time work and nothing else."

**Transition**

"Next: who is this for, and how big is the opportunity?"

---

## Slide 9 — Market Opportunity  ·  0:25

**Say**

"We're not going to hand you a trillion-dollar TAM. Uniswap holds a couple of billion in TVL, roughly a third on v4, and v4 has processed hundreds of billions in cumulative volume. How much of that is professionally managed isn't measured in any source we could cite, so we won't invent it.

What we do know is who feels the pain first: token teams and protocols that already pay for liquidity management and would prefer to pay only for outperformance, backed by a bond. v4 is also the first version where this benchmark can live inside the pool itself. Adoption needs that pull. Curators won't volunteer for lower pay unless depositors or protocols demand it, and we say that openly in our product doc."

**Transition**

"Here's how the money flows, and why it is sustainable."

---

## Slide 10 — Economic Model & Economics  ·  0:35

**Say**

"The economics are deliberately simple. The curator is paid a share of what they add beyond the benchmark, held in escrow for a period. If they lose to the benchmark, that escrow is clawed back, and then their bond pays depositors. Depositors pick their risk: StableLP gets a target return first, ActiveLP takes the upside and absorbs the first losses, and a minimum ActiveLP ratio makes sure the cushion actually exists.

Here's a spec example: curator trails the benchmark by three ninety-nine, the bond pays that, and the tranches still gain because the market was up. On Sepolia, scenario B shows the real mechanism: the curator chased price, got a minus thirty-four grade, escrow was clawed back and the bond went from one hundred to sixty-five seventy-seven. Defaults are demo values with hard bounds, and we don't charge a protocol fee or issue a token. Sustainability for the protocol itself is future work: we haven't designed a protocol revenue stream, and we say so."

**Transition**

"What does this change at scale?"

---

## Slide 11 — Impact, Scalability & Ecosystem Value  ·  0:15

**Say**

"If this pattern spreads, managers become comparable, because every one of them is measured against the same kind of untouched position, something TVL and APY dashboards can't provide. Skilled curators get a record they can't fake; depositors get accountability. We scale by deploying more vaults, one per pool. And we're upfront about the limits: a bond that's tiny compared with assets under management is cosmetic, and we make no claim about better trader execution."

**Transition**

"Here's where we are and what's next."

---

## Slide 12 — Roadmap & Next Steps  ·  0:25

**Say**

"Here's the status. The core loop works end to end on testnet. Several pieces are built in a reduced form so we could ship a coherent system. The most important gap is withdrawal liveness: today an oracle outage can delay settlement and with it queued withdrawals. The spec requires an oracle-free fallback; we haven't built it yet, and our docs list it as an open finding. After that: a production oracle adapter, keeper rebalances, pause and timelocks, fork tests, a reproducible replay so our motivating numbers can be independently checked, and an audit before any real funds."

**Transition**

"To close, back to the one idea."

---

## Slide 13 — Closing  ·  0:15

**Say**

"Today's managed liquidity pays for motion. Holdfast pays for the difference a manager actually makes, measured inside the pool by a position they can't touch, and backed by their own bond. Skill risk to the curator; market risk to the tranches; every loss has an owner. We built it on Uniswap v4's primitives, tested it, and ran it on-chain. Thank you. We'd love your questions."

**Transition**

Move straight to Q&A.

---

## 4. Likely judge questions (prep, not slides)

| Question | Honest answer from the repo |
|---|---|
| Why is a dust benchmark valid? | It earns from the same swaps and fee growth. At very small size and TVL, fee rounding adds noise; `benchmarkBps` has a floor of 1 bps and a minimum benchmark liquidity guard (SECURITY §5). |
| Can the curator game the benchmark? | The curator never chooses it; range is oracle-centred with an immutable width (T-03, T-21 tests). A one-directional move that starves the benchmark was found and fixed (ADR-032). |
| Can the curator steal funds? | They can only call `rebalance(lower, upper)`; the curator book can pay only their own matured bond withdrawal and vested fees (T-10, T-11, T-22). |
| What if the oracle fails? | Swaps are unaffected (never revert). Settlement can be blocked and withdrawals delayed. **Not yet mitigated** (T-13). |
| Is the $13/−$3 replay real? | It is a project-provided claim we have not been able to reproduce from the repo; we don't rely on it. |
| Audited? | No. |
