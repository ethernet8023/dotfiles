-- Balance snapshots: what an institution says an account holds, as of a date.
--
-- This is not a ledger. Transactions say how money moved; a balance says what
-- is left. Wealthsimple's investing accounts have no per-transaction feed worth
-- importing, so snapshots are their whole story.
--
-- Sign: positive = the institution holds money for you (cash, investments),
-- negative = you owe it (a card). A sum across accounts is then a net position,
-- and it matches transactions, where money out is negative.
--
-- amount_cents is integer cents, like every other money column here. detail
-- keeps the source's own breakdown (cash vs market value, positions) as JSON
-- rather than columns: the shapes differ per institution and none of it is
-- needed to show a balance.
--
-- UNIQUE(account_id, as_of, source) is deliberate: re-reading the same day
-- updates the figure instead of stacking a second row, and two sources can
-- disagree about one account on one day without overwriting each other.

CREATE TABLE balances (
  id INTEGER PRIMARY KEY,
  account_id INTEGER NOT NULL REFERENCES accounts(id),
  as_of TEXT NOT NULL,            -- ISO 'YYYY-MM-DD': the day the figure is for
  amount_cents INTEGER NOT NULL,
  source TEXT NOT NULL,           -- 'wealthsimple' | 'cibc' | 'manual'
  detail TEXT,                    -- JSON: the source's breakdown, unparsed
  captured_at TEXT NOT NULL,      -- when it was read; differs from as_of
  UNIQUE(account_id, as_of, source)
);
CREATE INDEX idx_balances_as_of ON balances(as_of);
CREATE INDEX idx_balances_account ON balances(account_id, as_of);

-- Accounts now come from more than one institution, and a source's own id is
-- what maps an incoming balance to the right row. The partial unique index is
-- what stops a re-read from creating a second 'Wealthsimple TFSA'.
--
-- kind stays free text: 'credit' (a card), 'debit' (cash) and now 'investment'
-- (market value) are the values in use. Nothing enforces the list, so a new
-- institution does not need a migration.
ALTER TABLE accounts ADD COLUMN institution TEXT;
ALTER TABLE accounts ADD COLUMN external_id TEXT;
CREATE UNIQUE INDEX idx_accounts_source
  ON accounts(institution, external_id) WHERE external_id IS NOT NULL;
