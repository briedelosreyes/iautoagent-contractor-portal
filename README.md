# iautoagent-contractor-portal
iAutoAgent contractor assignments and commission portal

## Operations and release acceptance

- [Operating guide](OPERATING_GUIDE.md): payroll preparation, recording payments, user management and Sales Agent filters.
- [Final acceptance report](ACCEPTANCE_REPORT.md): November 27, 2026 release checks and corrections.
- [Repeatable payroll checks](acceptance/verify-final-payroll.sql): controlled database tests that roll back all writes.
- [Interface regression checks](acceptance/verify-ui.mjs): per-period payroll filters and detail controls.

Payroll and Users & Rates are managed by the **Director of Operations**. **Payroll Team** is retired as an assignable role. **Mark as Paid** records an externally sent payment and does not transfer money.
