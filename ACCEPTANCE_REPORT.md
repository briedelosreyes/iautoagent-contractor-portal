# Contractor Portal Final Acceptance

**Result: PASS — this release is complete.**

**Acceptance date:** November 27, 2026, Central Time.

This acceptance covers the contractor payment tracker, Director of Operations access, Users & Rates, retirement of the Payroll Team role, and Sales Agent status filtering. The production interface and database functions were checked, defects were corrected, and the corrected interface was verified live.

## Acceptance results

| Area | Check | Result |
| --- | --- | --- |
| Director access | Director of Operations title is shown; existing management permissions remain assigned | Pass |
| Users & Rates | Open and save the director profile without changing its roles, rate, or eligibility | Pass |
| User validation | Missing role and zero Car Concierge rate block invitation submission | Pass |
| Retired payroll access | Payroll Team is absent from assignable roles; Payroll View is archived with no active roles | Pass |
| Payroll generation | Generate a payroll with eligible work; refresh the same run without creating another run | Pass, transaction rolled back |
| Calculation | Contractor amounts reconcile with source lines and payroll totals | Pass, transaction rolled back |
| Payment recording | Director can record payment without a separate approval; Car Concierge cannot | Pass, transaction rolled back |
| Payment protections | Changed amounts, future dates, duplicate recording, and changes to paid amounts/source lines are rejected | Pass, transaction rolled back |
| Audit trail | Payment event records the responsible director and amount | Pass, transaction rolled back |
| Legacy rejected runs | Already-paid sources cannot re-enter a new payroll even when their old run has a rejected workflow status | Pass, transaction rolled back |
| Payroll interface | Search, Paid/Unpaid filtering, empty results, Expand All and Collapse All operate independently for each run | Pass, live and regression checks |
| Refresh behavior | Search remains set after a completed data refresh | Pass, live |
| Sales Agent directory | Active shows 2 agents, Inactive shows 1, All shows 3; default is Active | Pass, live |
| Data preservation | Before/after checksums match for payroll periods, runs, items, lines, events, profiles and payroll notifications | Pass |

## Defects corrected during acceptance

1. **Expand All and Collapse All:** the controls were setting an attribute on contractor cards instead of opening the nested detail elements. They now open and close the correct details, within the selected run.
2. **Filters affecting other periods:** search, status filtering and empty-result messages now belong to their own payroll run. A duplicate filter listener was removed.
3. **Unsupported draft cancellation:** an old button referenced a database function that is not installed. The unsupported button was removed from the simple payment-tracking interface.
4. **Paid sources in legacy rejected runs:** duplicate-source checks now continue excluding paid items even when an old run is marked rejected.
5. **Paid-run recalculation:** generation now refuses a refresh containing recorded payments before attempting to rebuild it.
6. **Stale payment item:** payment recording now explicitly rejects a missing or changed payroll item after acquiring its run lock.

## Production record checks

Existing paid payroll entries and the recorded paid total were reviewed on the live portal and remained intact. Detailed payroll amounts stay in the portal and local verification evidence.

No real payments were sent or marked paid during acceptance. No user invitations were sent. The live profile save retained the existing settings. Generation and payment write tests ran in a database transaction and rolled back. Matching before/after checksums confirmed that these tests left production records unchanged.

## Repeatable verification and maintenance

- [Operating guide](OPERATING_GUIDE.md)
- [Payroll acceptance test](acceptance/verify-final-payroll.sql)
- [Interface regression checks](acceptance/verify-ui.mjs)
- [Applied payroll safeguards](acceptance/payroll-hardening.sql)

Detailed local evidence is stored in the project's `acceptance` folder as `payroll-test-results.json`, `ui-test-results.json`, and `live-ui-results.json`. The interface regression suite passed nine checks. The SQL test must retain its rollback and fixture guards when rerun.

**Open blockers for this release: none.**

The portal records externally sent payments; payment execution and reconciliation against the payment service remain normal payroll operations. Separate assignment/calendar delivery and commission-calculation workflows are outside this release's acceptance scope.
