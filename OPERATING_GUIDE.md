# Contractor Portal Operating Guide

The Director of Operations manages users, reviews contractor payroll, and records payments at [portal.iautoagent.com](https://portal.iautoagent.com/). No Payroll Team role or separate payroll approval is required for this workflow.

## Review and prepare payroll

1. Open **Contractor Payments**.
2. Set **Payroll date** to a date inside the period you want. The periods are the 1st–15th and 16th–last day of each month, using Central Time.
3. Choose **Generate Draft Payroll** when there is no run. For an editable unpaid draft, choose **Refresh Draft Payroll** to rebuild its totals from eligible completed work, cancellation pay, and approved costs.
4. Expand each contractor and check the source assignments, payable hours, rates, costs, and total. Resolve missing or incorrect amounts before recording payment.
5. Use the search and **All payment statuses / Paid / Unpaid** filter within a period to narrow its contractors. Each period has independent filters. **Expand All** and **Collapse All** affect that period only.

The plain **Refresh** button reloads saved records. It does not recalculate payroll. A period without eligible sources cannot generate an empty payroll run.

## Record payments

1. Send the contractor's payment through your usual payment service.
2. Find the correct period and contractor in **Contractor Payments**.
3. Click **Mark as Paid**, review the contractor and amount in the confirmation, and confirm.
4. Check that the contractor now shows **Paid**, with a recorded date. The period's paid count and **Paid to Date** total update automatically.

**Mark as Paid records a payment; it does not send money.** The simple button records the Central Time date on which you mark the payment. Duplicate payment records are rejected.

Recorded payments and their source details are locked. Payroll containing a recorded payment cannot be recalculated. If a recorded amount needs correction, arrange an audited correction with the portal maintainer; there is no ordinary undo button.

## Manage users and rates

1. Open **Users & Rates**.
2. To add a user, choose **Add User**, enter their name and email, select their role, and enter a positive hourly rate if they are a Car Concierge. Sending the invitation emails that person.
3. To update a user, choose **Edit User**. Review their roles, rate, and any commission eligibility, then choose **Save User**.
4. To stop someone's access while retaining history, choose **Archive User**, enter a reason, and confirm. Unresolved assignments may need to be resolved first.
5. Switch between **Active Users** and **Archived Users** to review access. Restore only accounts that should regain access.

Your **Director of Operations** role includes user management and contractor payroll. Its existing internal permission identifier remains unchanged. **Payroll Team** is no longer an assignable role. The obsolete **Payroll View** account is archived; keep it archived.

## Filter Sales Agents

1. Open **Sell Smart Agent Directory**.
2. Use **Agent status** to choose **Active**, **Inactive**, or **All**. The counts show how many agents belong to each group.
3. **Active** is the default. To change an agent's directory status, choose **Edit**, change their Active setting, and save.

The directory's Active setting controls directory status. Portal-account access is managed separately in **Users & Rates**.

## Routine closeout

- Check the correct payroll period before marking payments.
- Review unpaid contractors and reconcile the displayed totals with your payment-service records.
- Confirm inactive staff are archived and Sales Agent directory statuses are current.
- Keep the operating guide and acceptance report with the source repository when making future changes.

## Maintenance references

- [Final acceptance report](ACCEPTANCE_REPORT.md)
- [Payroll acceptance checks](acceptance/verify-final-payroll.sql)
- [Interface regression checks](acceptance/verify-ui.mjs)
- [Payroll safeguard migration](acceptance/payroll-hardening.sql)

The SQL acceptance checks use transactions that roll back. Run them only through the authorized database administration session and preserve their rollback behavior. They must not be used to create real payment records.
