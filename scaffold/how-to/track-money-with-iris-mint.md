---
category: Finance
level: beginner
tags: [mint, money, budget, receipts, expenses, finance]
duration_min: 12
---
# How to: Track money with IRIS Mint

## What this does

Mint answers one question — **are we spending more than we said we would?** — and proves the
answer ties to real rows rather than a number someone typed.

You set caps, get transactions in (typed by hand, imported from a CSV, scanned out of email,
or read off a photo of a bill), tag each one with the money it counts against, and read one
screen: budget vs actual vs remaining.

This is **your own books** — what you spend. It is not the same thing as
`iris commerce`, which is money customers pay you. See "Where this stops" at the end.

## Prerequisites

- IRIS CLI authenticated (`iris whoami`)
- Nothing else. Mint works with no setup — you will just have no caps to compare against.

## The one screen that matters

```bash
iris mint status
```

```
  Food & Home — monthly  group:food  2026-09-01 → 2026-09-30
    ░░░░░░░░░░░░░░░░░░░░░░░░   0%  $0.00 / $320.00  $320.00 left
      · dining             $0.00
      · groceries          $0.00
      · household          $0.00
```

Add `--scope business` for the business books, `--period monthly` to narrow it, `--json` to
pipe it somewhere.

**Read the warnings above the bars.** Mint tells you when two budgets cover the same category:

```
"groceries" is covered by 5 active budgets — those dollars are counted in each,
so the TOTAL double-counts them
```

That line is the point. A budget tool that silently sums overlapping caps gives you a total
that is wrong in the safe-looking direction.

## Steps

### 1. Set what you are allowed to spend

```bash
iris mint budgets                      # what caps exist today, as a tree
```

A budget measures **one or more categories**, or a **group** of them:

```bash
iris mint budget set rent --cap 1795.21 --add rent --kind bill
iris mint budget set food --cap 320 --group food      # a group: one cap over several categories
iris mint budget set fuel --cap 120 --add fuel --add tolls --period monthly
iris mint budget set food --cap 350                    # rerun to change it; only what you pass changes
iris mint budget rm fuel                               # turn it off (kept, inactive)
```

Every `set` and `rm` runs the spend policy, is written to `iris mint audit`, and with `--json`
answers `{ok, entity, key, before, after, changed}`. A refusal exits non-zero and names its
`reason` and `field`. Add `--dry-run` to see what would be written.

**Budgets can sit inside budgets.** Give a budget a `--parent` and it becomes part of that one:

```bash
iris mint budget set dining    --cap 50  --add dining    --parent food
iris mint budget set groceries --cap 220 --add groceries --parent food
```

Three rules keep the tree honest:

- **A parent's spend is its whole subtree**, each category counted once. `status` shows how much
  of the parent's cap its children have claimed (`allocated`) and how much is left unassigned.
- **A category is measured once per tree.** Two siblings on `groceries` is refused
  (`counted_twice`). A separate top-level budget on the same category is allowed, with a warning:
  it is a second way of looking at the money, not more money.
- **Totals add top-level budgets only**, so a parent and its children are never summed together.

`rm` refuses a parent that still has live children: move or remove them first.

A budget with no cap cannot produce a variance — Mint says so rather than showing 0%:

```
Mia — standing obligations  personal · monthly  $0.00
  no cap set — this budget cannot produce a variance
```

### 2. Get transactions in

Four ways in, all idempotent — **running any of them twice changes nothing**:

```bash
# One line, by hand
iris mint spend 6.40 coffee -c dining
iris mint spend 240 "office chair" -c equipment -s business -d 2026-09-14

# A bank or card CSV export
iris mint import ~/Downloads/statement.csv -s business

# Receipts sitting in your email
iris mint scan

# A photo or PDF of a bill
iris mint bill ~/Desktop/verizon-september.pdf -c phone -s business
```

`scan` and `bill` are **verified** — the figures are read off the document, not guessed at.

### 3. Say whose money it is

Two different questions, two different flags, and confusing them is the usual reason a
business P&L looks wrong:

```bash
iris mint scope business --untagged     # which books it counts against
iris mint paid-from personal --tx 42    # which card actually paid
```

When those differ, the transaction is a reimbursement, and Mint keeps the list:

```bash
iris mint reimbursable
```

One invoice covering several things gets divided rather than filed under a guess:

```bash
iris mint split 42 --into "campaignA=360.00,campaignB=240.00"
```

### 4. Prove the numbers

```bash
iris mint verify
```

```
  ✓ Food & Home — monthly    claims $0.00  ·  0 row(s) sum to $0.00
  All 6 figure(s) tie to the ledger
```

Every reported figure is recomputed from the rows behind it. This is the difference between a
dashboard and a set of books.

```bash
iris mint audit                        # every change ever made, immutable
iris mint doctor                       # rows that would fail your current policy
iris mint snapshot                     # record today's position
iris mint trend                        # how it has moved since
```

### 5. Stop bad rows at the door

```bash
iris mint policy show
iris mint policy set --require-category --require-group
```

Policy is enforced **before a write**, so the books do not fill with uncategorised rows that
someone has to clean up later. `iris mint doctor` lists the rows already there that would not
pass it.

## Where this stops — read this before you plan around it

- **Commerce sales now appear here** (since 2026-09-20). A paid sale posts three rows into the
  same books: the sale as income, the platform fee as an expense, and — once the payout
  actually runs — the transfer to your account. `iris mint status` shows them under **Money
  in**, with net. Nobody has to run anything: it happens on the payment. To backfill older
  sales, an operator runs `commerce:post-to-books --seller <workspace> --apply`.
  A payout is shown apart from spending, because it is your own money moving to your bank.
- **`iris mint status` has been seen to hang before printing anything** — once, for 20+
  minutes, producing no output at all. It has not reproduced since (three attempts, plain and
  piped, all finished). If it happens to you, `--json` returned promptly in the same
  conditions. Tracked as #186318; the cause is not yet known, so do not assume a workaround.
- Mint is not an accounting system and does not file anything. For double-entry accounts and
  a QuickBooks path, see `track-finances-atlas-ledger`. That recipe covers `iris atlas:ledger`,
  which writes to **the same transactions** Mint reads — two views over one store, not two
  stores. Anything either one records, the other can see.

## Troubleshoot

| Symptom | Cause |
| --- | --- |
| Total looks too high | Two budgets cover the same category — read the overlap warning above the bars |
| A budget shows 0% and never moves | No cap set; it cannot produce a variance |
| Business numbers look wrong | `--scope` (whose books) confused with `paid-from` (whose card) |
| `iris mint status` never returns | Known, not yet understood (#186318). Try `--json`; report it if it recurs |
| Importing the same CSV twice | Safe, by design — import is idempotent |
