# Project context

This repo (royco-dusk) is an additions-only fork of royco-dawn. All Dawn code is unchanged; the
additions are the Dusk reference implementation (kernel/solver, rate-refresh hook, pool-state
adapters) and the convergence-proof program under analysis/convergence/.

## Repository layout

- Prior analysis and docs corpus: ~/royco-dawn/analysis and ~/royco-dawn/docs. READ-ONLY. Never
  modify anything under ~/royco-dawn, and never write outputs there.
- royco-dawn also contains Python scripts (under analysis/ and possibly elsewhere). Treat them as
  unverified until a session has read and validated them; see the script inventory in
  analysis/convergence/00-inventory-and-notation.md.
- Balancer V3 pool math (E-CLP, 2-CLP, Weighted, Stable): submodule at lib/balancer-v3-monorepo.
- Gyro 3-CLP: NOT in V3. It was built on Balancer V2, and lives in the Gyro monorepo at
  ~/gyro-pools (under contracts/3clp).
- All new analysis outputs go in analysis/convergence/ in this repo, with numbered prefixes
  (00-, 01-, ...) in program order.
- The program's notation standard, glossary, and claim ledger:
  analysis/convergence/00-inventory-and-notation.md. Use its notation in all documents and code
  comments.
- Design facts that supersede corpus assumptions live in analysis/convergence/design-inputs.md.
  It is authoritative over the corpus and the reference implementation where they conflict.
- Two artifact classes: records (00-review.md, docs/delivered-notion/, the ~/royco-dawn corpus)
  are immutable history and are never edited; references (the inventory, design-inputs.md, this
  file) are living documents, repaired in place with the change record in the commit message.
- Branch note: this is the clamped-implementation branch. It adds the demand clamp (the integral
  form Vhat = integral of min(D, N), per the paper Section 3.3 and 5.5) to the junior BPT
  valuation. The convergence deliverables 01 and 02 under analysis/convergence/ describe the
  PRE-clamp design on the reference-implementation branch; treat their bounds and uniqueness
  results as the non-clamped baseline that the clamp work revisits, not as descriptions of this
  branch's code.
- The Royco Dusk paper (the build spec for the design): ~/royco-dusk-paper/royco_dusk_paper.pdf.
  READ-ONLY sibling repo, kept current. Never modify anything under ~/royco-dusk-paper.
  
## Analytical discipline

- All numerical calculations use Python, shown or shipped so they are auditable. No mental
  arithmetic in memos.
- Every numerical claim in a deliverable must be reproducible by a script committed alongside the
  document, runnable with no arguments and producing pass/fail or table output.
- Counterintuitive findings require independent re-derivation in a fresh session before adoption.
- Pin and record commit hashes for every external repo read (this repo's HEAD, the V3 submodule
  hash, the V2 checkout hash).
- Work sequentially. Do not spawn parallel subagents or split tasks across concurrent agents.
  The program's quality control depends on each step reading completed prior outputs and on
  verification happening in genuinely fresh sessions; parallel execution defeats both. If a task
  seems to invite parallelism, it is a signal the prompt should be split into sequential
  sessions instead. Within a session, finish reading before writing and finish each section
  before starting the next.
- Every claim grounded in code or corpus carries an exact verbatim quote (verifiable by
  grep -F) and the file path. Paraphrases are not citations. Approximate or reconstructed
  quotes are treated as fabrication. Outputs will be machine-audited: every quoted string
  is grepped against its cited file, and any miss invalidates the section it supports.

## Deliverable structure

- Deliverables are written for strong engineers comfortable with basic calculus but not with
  advanced analysis. Concepts beyond that level (Lipschitz conditions, contractions, fixed-point
  theory) get a short plain-language definition at first use. The glossary in
  analysis/convergence/00-inventory-and-notation.md is the canonical home for these definitions;
  reuse them verbatim.
- Every deliverable has three layers: (1) an engineering statement of the result and its
  operational conditions, readable without the appendix; (2) verification scripts that check the
  claims empirically against the real pool/waterfall code (short property checks with pass/fail
  output, never symbolic re-derivations); (3) full proofs as appendices, self-contained, with
  each theorem cross-referenced to the Layer 1 claims and harness checks it supports.

## Writing conventions

- No em-dashes, no smart characters, no banned phrases.
- Lines wrapped at ~120 characters (tolerance to 123). Use Python len(line) for line-length
  surveys, not awk, especially in formula-heavy files.
- Prose over bullets except in ledgers, inventories, and tables.
- Final-form writing: no revision blocks, no process labels, no session references, no
  "(original derivation gave X)" parentheticals.
- Minimal diffs to working code; do not rewrite from scratch.
- "Lemma" refers exclusively to proof elements (Lemma A: valuation monotonicity; Lemma B: waterfall
  monotonicity and 1-Lipschitz). Architecture is "the design"; the rejected alternative, when it
  must be contrasted, is "the rejected design" (rate injected through the external price). Do not
  use "Design A" or "Design B" in new writing.
