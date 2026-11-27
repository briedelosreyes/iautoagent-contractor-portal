# Contractor Portal Final Acceptance

**Result: Payroll/access release PASS; whole-project acceptance OPEN.**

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

**Open blockers for the original payroll/access release: none. Whole-project blockers are listed below.**

The portal records externally sent payments; payment execution and reconciliation against the payment service remain normal payroll operations. The expanded whole-project checks below extend the original release scope.


## Expanded acceptance — November 27, 2026

| Area | Observed result |
| --- | --- |
| Assignment creation and validation | Pass: missing appointment rejected; valid request created in a rolled-back fixture |
| Acceptance and ownership | Pass: assigned concierge accepted; wrong concierge and stale version rejected |
| Decline and reassignment | Pass: short explanation rejected; decline enters open pool; reassignment updates recipient and request version |
| Time and completion | Pass: location required, start/end GPS recorded, missing photos/video ratings rejected, completion status tracked |
| Additional costs | Pass: contractor request, Director approval amount/audit, self-approval rejection, duplicate review rejection |
| Cancellation | Pass: accepted unstarted assignment can be canceled with reason and actor; strict timing boundaries pass; unrelated concierge and Listing Agent without scheduler ownership rejected |
| Archive | Pass: mistaken unstarted fixture is soft-deleted with reason/actor audit |
| Commission | Pass: run generation/idempotency, invalid dates and unauthorized generation rejected, rule rate and calculated amount reconcile |
| Worker and UI regressions | Pass: 9 payroll interface checks, 3 workflow feedback/validation checks, 5 calendar worker checks |
| Live calendar transport | Pass: an isolated own-account event was created, edited, and canceled under the same event ID |
| Completion-email transport | FAIL: the external handler returned `Unsupported notification_type.` |
| Email receipt and Calendar recipient/no-Meet delivery | OPEN: calendar self-organizer was removed from the guest list; this test proves event lifecycle, not recipient email delivery or no-Meet behavior |
| Retry operation | OPEN: worker restored as version 12 with preview-only default; scheduled invocation/backlog reconciliation not verified |
| Temporary diagnostic endpoint | Disabled: version 2 is an inert HTTP 410 handler with JWT verification enabled |

The SQL tests ran in transactions that rolled back. No real contractor was paid, no real assignment was canceled, and no historic notification backlog was replayed. The live calendar test used a clearly labeled internal fixture with only the authorized own-account address; cancellation returned success. Detailed delivery responses remain local and are not committed to the public repository.

### Additional corrections

- Published cancellation now uses an authorized server operation, requires a reason, supports eligible accepted work, and queues existing calendar cancellations.
- Calendar delivery failure after acceptance no longer presents successful acceptance as a failure.
- Cancellation ownership is fail-closed when the original scheduler is missing. Applied follow-up migration: `cancel_assignment_reject_missing_scheduler_ownership`.
- Restored the complete calendar worker from a deployed fragment. Preview is the default, execution is explicit, and stale non-active assignment invitations are skipped. This is a safeguarded restoration, not an enabled automatic retry service.

### Completion gate

Do not mark the whole project complete until all of the following are demonstrated:

1. Locate and update the deployed Google Apps Script handler to support completion and additional-cost notifications, with correct recipients, content, durable idempotency, error recording, and retry. The database currently marks completions pending, but the deployed edge service has no completion dispatcher. Both the handler and dispatch path must be completed.
2. Verify an actual notification reaches the authorized test mailbox through the production path, and confirm event invitations/cancellations and no-Meet requirements.
3. Reconcile the calendar backlog against authoritative appointment event IDs, then enable and verify an invocation path for retries. Do not replay old creates blindly.
4. Rerun the affected acceptance tests and inspect the signed-in live portal after publication. Chrome automation is currently timing out, so the latest authenticated visual check is not yet repeated.

Repeatable expanded checks: `acceptance/verify-remaining-workflows.sql` and `acceptance/verify-delivery-worker.mjs`. A runtime harness pass does not substitute for external delivery evidence.


### Published build verification

The published `https://portal.iautoagent.com/` response matched the tested local `index.html` byte-for-byte (SHA-256 `4e8989f8f04ab1694de220a04724cd1e7197c7b0f43ef555ea542b6d65e25ec7`). The downloaded live build passed all nine payroll interface checks and all three assignment workflow feedback/validation checks. This verifies the served build, while the signed-in visual check remains open because Chrome control is unavailable.

Health advisories returned no findings. The security advisor still reports existing privileged-function exposure notices and disabled leaked-password protection; intentional authenticated RPCs require their internal authorization checks and must not be blanket-revoked. Provider password protection should be reviewed separately: [Supabase password security](https://supabase.com/docs/guides/auth/password-security). This acceptance is not a blanket security certification.
