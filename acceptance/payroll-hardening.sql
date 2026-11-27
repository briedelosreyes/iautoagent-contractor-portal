-- Acceptance fixes: preserve paid sources even in legacy rejected runs,
-- reject paid-run refresh before making changes, and reject stale payment items.
begin;
CREATE OR REPLACE FUNCTION public.rebuild_car_concierge_payroll_run(p_payroll_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    actor_id uuid := auth.uid();

    actor_role text :=
        public.get_car_concierge_payroll_actor_role();

    selected_run record;

    item_count integer := 0;
    line_count integer := 0;
    run_total numeric := 0;
BEGIN
    IF actor_role IS NULL
       OR actor_role NOT IN (
           'admin',
           'client_services_director',
           'payroll_team',
           'service_role'
       )
    THEN
        RAISE EXCEPTION
            'You are not authorized to calculate payroll.';
    END IF;

    IF p_payroll_run_id IS NULL THEN
        RAISE EXCEPTION 'Payroll run ID is required.';
    END IF;

    SELECT
        payroll_run.id,
        payroll_run.status,
        payroll_run.payroll_period_id,
        payroll_period.period_start,
        payroll_period.period_end,
        payroll_period.status AS period_status
    INTO selected_run
    FROM public.car_concierge_payroll_runs AS payroll_run
    JOIN public.car_concierge_payroll_periods AS payroll_period
      ON payroll_period.id =
         payroll_run.payroll_period_id
    WHERE payroll_run.id = p_payroll_run_id
    FOR UPDATE OF payroll_run;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payroll run was not found.';
    END IF;

    IF selected_run.status NOT IN (
        'draft',
        'reopened'
    )
    THEN
        RAISE EXCEPTION
            'Only draft or reopened payroll runs can be recalculated. Current status: %.',
            selected_run.status;
    END IF;

    IF selected_run.period_status <> 'open' THEN
        RAISE EXCEPTION
            'The payroll period is closed and cannot be recalculated.';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtextextended(
            'car_concierge_payroll_run:'
            || p_payroll_run_id::text,
            0
        )
    );

    -- Existing payroll items are projections.
    -- Child line items are removed through the existing cascade.

    DELETE FROM public.car_concierge_payroll_items
    WHERE payroll_run_id = p_payroll_run_id;


    -- ========================================================
    -- Create one payroll item for each concierge with at least
    -- one eligible, non-archived payroll source.
    -- ========================================================

    WITH eligible_concierges AS (

        -- Completed assignments

        SELECT assignment.concierge_id
        FROM public.car_concierge_assignments AS assignment
        WHERE assignment.status IN (
            'completed',
            'approved'
        )
          AND COALESCE(
              assignment.is_deleted,
              false
          ) = false
          AND assignment.payroll_hold = false
          AND assignment.started_at IS NOT NULL
          AND assignment.ended_at IS NOT NULL
          AND assignment.ended_at >
              assignment.started_at
          AND (
              assignment.ended_at
              AT TIME ZONE 'America/Chicago'
          )::date BETWEEN
              selected_run.period_start
              AND selected_run.period_end
          AND NOT EXISTS (
              SELECT 1
              FROM public.car_concierge_payroll_line_items
                AS existing_line
              JOIN public.car_concierge_payroll_items
                AS existing_item
                ON existing_item.id =
                   existing_line.payroll_item_id
              JOIN public.car_concierge_payroll_runs
                AS existing_run
                ON existing_run.id =
                   existing_item.payroll_run_id
              WHERE existing_line.assignment_id =
                    assignment.id
                AND existing_line.line_type =
                    'assignment_time'
                AND existing_run.id <>
                    p_payroll_run_id
                AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
          )

        UNION

        -- Eligible late cancellations

        SELECT assignment.concierge_id
        FROM public.car_concierge_assignments AS assignment
        WHERE assignment.status = 'cancelled'
          AND COALESCE(
              assignment.is_deleted,
              false
          ) = false
          AND assignment.payroll_hold = false
          AND assignment.cancelled_at IS NOT NULL
          AND assignment.cancellation_pay_eligible = true
          AND assignment.cancellation_pay_hours > 0
          AND assignment.cancellation_pay_rate IS NOT NULL
          AND assignment.cancellation_pay_amount > 0
          AND (
              assignment.cancelled_at
              AT TIME ZONE 'America/Chicago'
          )::date BETWEEN
              selected_run.period_start
              AND selected_run.period_end
          AND NOT EXISTS (
              SELECT 1
              FROM public.car_concierge_payroll_line_items
                AS existing_line
              JOIN public.car_concierge_payroll_items
                AS existing_item
                ON existing_item.id =
                   existing_line.payroll_item_id
              JOIN public.car_concierge_payroll_runs
                AS existing_run
                ON existing_run.id =
                   existing_item.payroll_run_id
              WHERE existing_line.assignment_id =
                    assignment.id
                AND existing_line.line_type =
                    'cancellation_pay'
                AND existing_run.id <>
                    p_payroll_run_id
                AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
          )

        UNION

        -- Approved additional costs

        SELECT assignment.concierge_id
        FROM public.car_concierge_costs AS cost
        JOIN public.car_concierge_assignments AS assignment
          ON assignment.id = cost.assignment_id
        WHERE cost.status = 'approved'
          AND cost.approved_amount IS NOT NULL
          AND cost.approved_amount > 0
          AND COALESCE(
              cost.approved_at,
              cost.reviewed_at
          ) IS NOT NULL
          AND COALESCE(
              assignment.is_deleted,
              false
          ) = false
          AND assignment.payroll_hold = false
          AND (
              COALESCE(
                  cost.approved_at,
                  cost.reviewed_at
              )
              AT TIME ZONE 'America/Chicago'
          )::date BETWEEN
              selected_run.period_start
              AND selected_run.period_end
          AND NOT EXISTS (
              SELECT 1
              FROM public.car_concierge_payroll_line_items
                AS existing_line
              JOIN public.car_concierge_payroll_items
                AS existing_item
                ON existing_item.id =
                   existing_line.payroll_item_id
              JOIN public.car_concierge_payroll_runs
                AS existing_run
                ON existing_run.id =
                   existing_item.payroll_run_id
              WHERE existing_line.cost_id =
                    cost.id
                AND existing_line.line_type =
                    'approved_cost'
                AND existing_run.id <>
                    p_payroll_run_id
                AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
          )
    )
    INSERT INTO public.car_concierge_payroll_items (
        payroll_run_id,
        concierge_id,
        status,
        total_hours,
        assignment_pay,
        cancellation_pay,
        approved_costs,
        adjustments,
        gross_pay
    )
    SELECT
        p_payroll_run_id,
        eligible_concierges.concierge_id,
        CASE
            WHEN selected_run.status = 'reopened'
                THEN 'reopened'
            ELSE 'projected'
        END,
        0,
        0,
        0,
        0,
        0,
        0
    FROM eligible_concierges;


    -- ========================================================
    -- Completed assignment time
    -- ========================================================

    INSERT INTO public.car_concierge_payroll_line_items (
        payroll_item_id,
        assignment_id,
        cost_id,
        line_type,
        description,
        quantity,
        rate,
        amount,
        source_snapshot,
        created_by_profile_id
    )
    SELECT
        payroll_item.id,
        assignment.id,
        NULL,
        'assignment_time',

        'Assignment #'
        || assignment.assignment_number::text
        || ' — '
        || assignment.title,

        ROUND(
            (
                EXTRACT(
                    EPOCH FROM (
                        assignment.ended_at
                        - assignment.started_at
                    )
                )::numeric / 3600
            ),
            4
        ),

        assignment.hourly_rate,

        ROUND(
            ROUND(
                (
                    EXTRACT(
                        EPOCH FROM (
                            assignment.ended_at
                            - assignment.started_at
                        )
                    )::numeric / 3600
                ),
                4
            ) * assignment.hourly_rate,
            2
        ),

        jsonb_build_object(
            'source_type',
            'completed_assignment',

            'assignment_id',
            assignment.id,

            'assignment_number',
            assignment.assignment_number,

            'assignment_type_code',
            assignment.assignment_type_code,

            'title',
            assignment.title,

            'vehicle',
            assignment.vehicle,

            'status',
            assignment.status,

            'is_deleted',
            assignment.is_deleted,

            'started_at',
            assignment.started_at,

            'ended_at',
            assignment.ended_at,

            'inclusion_date_central',
            (
                assignment.ended_at
                AT TIME ZONE 'America/Chicago'
            )::date,

            'hourly_rate',
            assignment.hourly_rate,

            'payroll_notes',
            assignment.payroll_notes
        ),

        actor_id

    FROM public.car_concierge_assignments AS assignment

    JOIN public.car_concierge_payroll_items AS payroll_item
      ON payroll_item.payroll_run_id =
         p_payroll_run_id
     AND payroll_item.concierge_id =
         assignment.concierge_id

    WHERE assignment.status IN (
        'completed',
        'approved'
    )
      AND COALESCE(
          assignment.is_deleted,
          false
      ) = false
      AND assignment.payroll_hold = false
      AND assignment.started_at IS NOT NULL
      AND assignment.ended_at IS NOT NULL
      AND assignment.ended_at >
          assignment.started_at
      AND (
          assignment.ended_at
          AT TIME ZONE 'America/Chicago'
      )::date BETWEEN
          selected_run.period_start
          AND selected_run.period_end
      AND NOT EXISTS (
          SELECT 1
          FROM public.car_concierge_payroll_line_items
            AS existing_line
          JOIN public.car_concierge_payroll_items
            AS existing_item
            ON existing_item.id =
               existing_line.payroll_item_id
          JOIN public.car_concierge_payroll_runs
            AS existing_run
            ON existing_run.id =
               existing_item.payroll_run_id
          WHERE existing_line.assignment_id =
                assignment.id
            AND existing_line.line_type =
                'assignment_time'
            AND existing_run.id <>
                p_payroll_run_id
            AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
      );


    -- ========================================================
    -- Immutable late-cancellation pay snapshot
    -- ========================================================

    INSERT INTO public.car_concierge_payroll_line_items (
        payroll_item_id,
        assignment_id,
        cost_id,
        line_type,
        description,
        quantity,
        rate,
        amount,
        source_snapshot,
        created_by_profile_id
    )
    SELECT
        payroll_item.id,
        assignment.id,
        NULL,
        'cancellation_pay',

        'Late cancellation — Assignment #'
        || assignment.assignment_number::text
        || ' — '
        || assignment.title,

        assignment.cancellation_pay_hours,
        assignment.cancellation_pay_rate,
        assignment.cancellation_pay_amount,

        jsonb_build_object(
            'source_type',
            'late_cancellation',

            'assignment_id',
            assignment.id,

            'assignment_number',
            assignment.assignment_number,

            'assignment_type_code',
            assignment.assignment_type_code,

            'title',
            assignment.title,

            'vehicle',
            assignment.vehicle,

            'status',
            assignment.status,

            'is_deleted',
            assignment.is_deleted,

            'cancelled_at',
            assignment.cancelled_at,

            'inclusion_date_central',
            (
                assignment.cancelled_at
                AT TIME ZONE 'America/Chicago'
            )::date,

            'cancellation_minutes_before_start',
            assignment.cancellation_minutes_before_start,

            'cancellation_pay_eligible',
            assignment.cancellation_pay_eligible,

            'cancellation_pay_hours',
            assignment.cancellation_pay_hours,

            'cancellation_pay_rate',
            assignment.cancellation_pay_rate,

            'cancellation_pay_amount',
            assignment.cancellation_pay_amount,

            'cancellation_policy_version',
            assignment.cancellation_policy_version,

            'payroll_notes',
            assignment.payroll_notes
        ),

        actor_id

    FROM public.car_concierge_assignments AS assignment

    JOIN public.car_concierge_payroll_items AS payroll_item
      ON payroll_item.payroll_run_id =
         p_payroll_run_id
     AND payroll_item.concierge_id =
         assignment.concierge_id

    WHERE assignment.status = 'cancelled'
      AND COALESCE(
          assignment.is_deleted,
          false
      ) = false
      AND assignment.payroll_hold = false
      AND assignment.cancelled_at IS NOT NULL
      AND assignment.cancellation_pay_eligible = true
      AND assignment.cancellation_pay_hours > 0
      AND assignment.cancellation_pay_rate IS NOT NULL
      AND assignment.cancellation_pay_amount > 0
      AND (
          assignment.cancelled_at
          AT TIME ZONE 'America/Chicago'
      )::date BETWEEN
          selected_run.period_start
          AND selected_run.period_end
      AND NOT EXISTS (
          SELECT 1
          FROM public.car_concierge_payroll_line_items
            AS existing_line
          JOIN public.car_concierge_payroll_items
            AS existing_item
            ON existing_item.id =
               existing_line.payroll_item_id
          JOIN public.car_concierge_payroll_runs
            AS existing_run
            ON existing_run.id =
               existing_item.payroll_run_id
          WHERE existing_line.assignment_id =
                assignment.id
            AND existing_line.line_type =
                'cancellation_pay'
            AND existing_run.id <>
                p_payroll_run_id
            AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
      );


    -- ========================================================
    -- Approved additional costs
    -- ========================================================

    INSERT INTO public.car_concierge_payroll_line_items (
        payroll_item_id,
        assignment_id,
        cost_id,
        line_type,
        description,
        quantity,
        rate,
        amount,
        source_snapshot,
        created_by_profile_id
    )
    SELECT
        payroll_item.id,
        assignment.id,
        cost.id,
        'approved_cost',

        'Approved cost — Assignment #'
        || assignment.assignment_number::text
        || ' — '
        || cost.description,

        1,
        cost.approved_amount,
        cost.approved_amount,

        jsonb_build_object(
            'source_type',
            'approved_cost',

            'cost_id',
            cost.id,

            'assignment_id',
            assignment.id,

            'assignment_number',
            assignment.assignment_number,

            'assignment_is_deleted',
            assignment.is_deleted,

            'description',
            cost.description,

            'requested_amount',
            cost.amount,

            'approved_amount',
            cost.approved_amount,

            'status',
            cost.status,

            'request_source',
            cost.request_source,

            'submitted_at',
            cost.submitted_at,

            'approved_at',
            cost.approved_at,

            'reviewed_at',
            cost.reviewed_at,

            'inclusion_date_central',
            (
                COALESCE(
                    cost.approved_at,
                    cost.reviewed_at
                )
                AT TIME ZONE 'America/Chicago'
            )::date,

            'approved_by',
            cost.approved_by,

            'reviewer_role',
            cost.reviewer_role,

            'decision_notes',
            cost.decision_notes,

            'receipt_url',
            cost.receipt_url
        ),

        actor_id

    FROM public.car_concierge_costs AS cost

    JOIN public.car_concierge_assignments AS assignment
      ON assignment.id = cost.assignment_id

    JOIN public.car_concierge_payroll_items AS payroll_item
      ON payroll_item.payroll_run_id =
         p_payroll_run_id
     AND payroll_item.concierge_id =
         assignment.concierge_id

    WHERE cost.status = 'approved'
      AND cost.approved_amount IS NOT NULL
      AND cost.approved_amount > 0
      AND COALESCE(
          cost.approved_at,
          cost.reviewed_at
      ) IS NOT NULL
      AND COALESCE(
          assignment.is_deleted,
          false
      ) = false
      AND assignment.payroll_hold = false
      AND (
          COALESCE(
              cost.approved_at,
              cost.reviewed_at
          )
          AT TIME ZONE 'America/Chicago'
      )::date BETWEEN
          selected_run.period_start
          AND selected_run.period_end
      AND NOT EXISTS (
          SELECT 1
          FROM public.car_concierge_payroll_line_items
            AS existing_line
          JOIN public.car_concierge_payroll_items
            AS existing_item
            ON existing_item.id =
               existing_line.payroll_item_id
          JOIN public.car_concierge_payroll_runs
            AS existing_run
            ON existing_run.id =
               existing_item.payroll_run_id
          WHERE existing_line.cost_id =
                cost.id
            AND existing_line.line_type =
                'approved_cost'
            AND existing_run.id <>
                p_payroll_run_id
            AND (existing_run.status <> 'rejected' OR existing_item.status = 'paid')
      );


    -- ========================================================
    -- Aggregate contractor-level payroll items
    -- ========================================================

    UPDATE public.car_concierge_payroll_items AS payroll_item
    SET
        total_hours =
            aggregate.total_hours,

        assignment_pay =
            aggregate.assignment_pay,

        cancellation_pay =
            aggregate.cancellation_pay,

        approved_costs =
            aggregate.approved_costs,

        adjustments =
            aggregate.adjustments,

        gross_pay = ROUND(
            aggregate.assignment_pay
            + aggregate.cancellation_pay
            + aggregate.approved_costs
            + aggregate.adjustments,
            2
        )

    FROM (
        SELECT
            line.payroll_item_id,

            COALESCE(
                SUM(line.quantity) FILTER (
                    WHERE line.line_type =
                          'assignment_time'
                ),
                0
            ) AS total_hours,

            COALESCE(
                SUM(line.amount) FILTER (
                    WHERE line.line_type =
                          'assignment_time'
                ),
                0
            ) AS assignment_pay,

            COALESCE(
                SUM(line.amount) FILTER (
                    WHERE line.line_type =
                          'cancellation_pay'
                ),
                0
            ) AS cancellation_pay,

            COALESCE(
                SUM(line.amount) FILTER (
                    WHERE line.line_type =
                          'approved_cost'
                ),
                0
            ) AS approved_costs,

            COALESCE(
                SUM(line.amount) FILTER (
                    WHERE line.line_type =
                          'adjustment'
                ),
                0
            ) AS adjustments

        FROM public.car_concierge_payroll_line_items AS line

        GROUP BY line.payroll_item_id
    ) AS aggregate

    WHERE payroll_item.id =
          aggregate.payroll_item_id
      AND payroll_item.payroll_run_id =
          p_payroll_run_id;


    -- Remove contractor records with no payable lines.

    DELETE FROM public.car_concierge_payroll_items AS payroll_item
    WHERE payroll_item.payroll_run_id =
          p_payroll_run_id
      AND NOT EXISTS (
          SELECT 1
          FROM public.car_concierge_payroll_line_items AS line
          WHERE line.payroll_item_id =
                payroll_item.id
      );


    -- ========================================================
    -- Aggregate payroll-run totals
    -- ========================================================

    UPDATE public.car_concierge_payroll_runs AS payroll_run
    SET
        total_hours =
            aggregate.total_hours,

        total_assignment_pay =
            aggregate.total_assignment_pay,

        total_cancellation_pay =
            aggregate.total_cancellation_pay,

        total_approved_costs =
            aggregate.total_approved_costs,

        total_adjustments =
            aggregate.total_adjustments,

        total_payroll_amount = ROUND(
            aggregate.total_assignment_pay
            + aggregate.total_cancellation_pay
            + aggregate.total_approved_costs
            + aggregate.total_adjustments,
            2
        )

    FROM (
        SELECT
            COALESCE(
                SUM(item.total_hours),
                0
            ) AS total_hours,

            COALESCE(
                SUM(item.assignment_pay),
                0
            ) AS total_assignment_pay,

            COALESCE(
                SUM(item.cancellation_pay),
                0
            ) AS total_cancellation_pay,

            COALESCE(
                SUM(item.approved_costs),
                0
            ) AS total_approved_costs,

            COALESCE(
                SUM(item.adjustments),
                0
            ) AS total_adjustments

        FROM public.car_concierge_payroll_items AS item

        WHERE item.payroll_run_id =
              p_payroll_run_id
    ) AS aggregate

    WHERE payroll_run.id =
          p_payroll_run_id;


    SELECT COUNT(*)
    INTO item_count
    FROM public.car_concierge_payroll_items
    WHERE payroll_run_id =
          p_payroll_run_id;


    SELECT COUNT(*)
    INTO line_count
    FROM public.car_concierge_payroll_line_items AS line
    JOIN public.car_concierge_payroll_items AS item
      ON item.id =
         line.payroll_item_id
    WHERE item.payroll_run_id =
          p_payroll_run_id;


    SELECT total_payroll_amount
    INTO run_total
    FROM public.car_concierge_payroll_runs
    WHERE id = p_payroll_run_id;


    PERFORM public.write_car_concierge_payroll_event(
        p_payroll_run_id,
        NULL,

        CASE
            WHEN selected_run.status = 'reopened'
                THEN 'payroll_run_recalculated'
            ELSE 'payroll_run_calculated'
        END,

        selected_run.status,
        selected_run.status,
        actor_id,
        actor_role,
        run_total,
        NULL,

        jsonb_build_object(
            'period_start',
            selected_run.period_start,

            'period_end',
            selected_run.period_end,

            'payroll_item_count',
            item_count,

            'line_item_count',
            line_count,

            'business_time_zone',
            'America/Chicago',

            'archived_assignments_excluded',
            true
        )
    );


    RETURN jsonb_build_object(
        'payroll_run_id',
        p_payroll_run_id,

        'status',
        selected_run.status,

        'period_start',
        selected_run.period_start,

        'period_end',
        selected_run.period_end,

        'payroll_item_count',
        item_count,

        'line_item_count',
        line_count,

        'total_payroll_amount',
        run_total,

        'archived_assignments_excluded',
        true
    );
END;
$function$
  ;
CREATE OR REPLACE FUNCTION public.generate_car_concierge_payroll_run(p_reference_date date DEFAULT ((now() AT TIME ZONE 'America/Chicago'::text))::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    actor_id uuid := auth.uid();

    actor_role text :=
        public.get_car_concierge_payroll_actor_role();

    selected_period_id uuid;
    selected_period record;

    existing_run record;

    next_run_number integer;
    v_payroll_run_id uuid;

    calculation_result jsonb;
    generated_item_count integer;

    generation_action text;
BEGIN
    -- ========================================================
    -- Authorization
    -- ========================================================

    IF actor_role IS NULL
       OR actor_role NOT IN (
           'admin',
           'client_services_director',
           'payroll_team',
           'service_role'
       )
    THEN
        RAISE EXCEPTION
            'You are not authorized to generate payroll.';
    END IF;

    IF p_reference_date IS NULL THEN
        RAISE EXCEPTION
            'Payroll reference date is required.';
    END IF;


    -- ========================================================
    -- Resolve or create the payroll period
    -- ========================================================

    selected_period_id :=
        public.ensure_car_concierge_payroll_period(
            p_reference_date,
            actor_id
        );

    /*
     * Serialize generation requests for this payroll period.
     * This prevents two simultaneous browser requests from
     * creating separate draft payroll runs.
     */

    PERFORM pg_advisory_xact_lock(
        hashtextextended(
            'car_concierge_payroll_period:'
            || selected_period_id::text,
            0
        )
    );

    SELECT *
    INTO selected_period
    FROM public.car_concierge_payroll_periods
    WHERE id = selected_period_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'The payroll period could not be found.';
    END IF;

    IF selected_period.status <> 'open' THEN
        RAISE EXCEPTION
            'The payroll period is closed and cannot be recalculated.';
    END IF;


    -- ========================================================
    -- Find the existing non-rejected run, if one exists
    -- ========================================================

    SELECT
        payroll_run.id,
        payroll_run.run_number,
        payroll_run.status
    INTO existing_run
    FROM public.car_concierge_payroll_runs AS payroll_run
    WHERE payroll_run.payroll_period_id =
          selected_period_id
      AND payroll_run.status <> 'rejected'
    ORDER BY
        payroll_run.run_number DESC,
        payroll_run.generated_at DESC
    LIMIT 1
    FOR UPDATE;


    -- ========================================================
    -- Refresh an editable existing run
    -- ========================================================

    IF FOUND THEN
        IF EXISTS (SELECT 1 FROM public.car_concierge_payroll_items WHERE payroll_run_id=existing_run.id AND status='paid') THEN
            RAISE EXCEPTION 'This payroll contains recorded payments and cannot be recalculated.';
        END IF;
        IF existing_run.status IN (
            'draft',
            'reopened'
        )
        THEN
            v_payroll_run_id := existing_run.id;
            next_run_number := existing_run.run_number;
            generation_action := 'refreshed';

            UPDATE public.car_concierge_payroll_runs
            SET
                generated_by_profile_id = actor_id,
                generated_at = now(),
                updated_at = now()
            WHERE id = v_payroll_run_id;

            calculation_result :=
                public.rebuild_car_concierge_payroll_run(
                    v_payroll_run_id
                );

        ELSE
            RAISE EXCEPTION
                'Payroll Run #% is currently %. It cannot be recalculated. Only draft or reopened payroll runs may be refreshed.',
                existing_run.run_number,
                existing_run.status;
        END IF;


    -- ========================================================
    -- Create the first or next eligible draft
    -- ========================================================

    ELSE
        SELECT
            COALESCE(
                MAX(payroll_run.run_number),
                0
            ) + 1
        INTO next_run_number
        FROM public.car_concierge_payroll_runs
            AS payroll_run
        WHERE payroll_run.payroll_period_id =
              selected_period_id;

        INSERT INTO public.car_concierge_payroll_runs (
            payroll_period_id,
            run_number,
            status,
            generated_by_profile_id,
            generated_at,
            total_hours,
            total_assignment_pay,
            total_cancellation_pay,
            total_approved_costs,
            total_adjustments,
            total_payroll_amount
        )
        VALUES (
            selected_period_id,
            next_run_number,
            'draft',
            actor_id,
            now(),
            0,
            0,
            0,
            0,
            0,
            0
        )
        RETURNING id
        INTO v_payroll_run_id;

        generation_action := 'created';

        calculation_result :=
            public.rebuild_car_concierge_payroll_run(
                v_payroll_run_id
            );
    END IF;


    -- ========================================================
    -- Prevent an empty payroll run
    -- ========================================================

    SELECT COUNT(*)
    INTO generated_item_count
    FROM public.car_concierge_payroll_items
        AS payroll_item
    WHERE payroll_item.payroll_run_id =
          v_payroll_run_id;

    IF generated_item_count = 0 THEN
        RAISE EXCEPTION
            'No eligible payroll sources were found for % through %.',
            selected_period.period_start,
            selected_period.period_end;
    END IF;


    -- ========================================================
    -- Return the refreshed or newly created payroll result
    -- ========================================================

    RETURN calculation_result
        || jsonb_build_object(
            'run_number',
            next_run_number,

            'period_label',
            selected_period.period_label,

            'generation_action',
            generation_action,

            'existing_run_refreshed',
            generation_action = 'refreshed'
        );
END;
$function$
  ;
create or replace function public.record_car_concierge_payroll_item_payment(
  p_payroll_item_id uuid, p_paid_date date, p_payment_reference text,
  p_expected_amount numeric
) returns jsonb language plpgsql security definer set search_path to '' as $function$
declare
  v_actor uuid := auth.uid();
  v_role text := public.get_car_concierge_payroll_actor_role();
  v_run public.car_concierge_payroll_runs%rowtype;
  v_item public.car_concierge_payroll_items%rowtype;
  v_run_id uuid;
  v_paid_at timestamptz;
  v_reference text := nullif(btrim(p_payment_reference),'');
  v_remaining integer;
begin
  if v_actor is null or v_role is null or v_role <> 'client_services_director' then
    raise exception 'You are not authorized to record payroll payments.';
  end if;
  if p_paid_date is null or p_paid_date > (now() at time zone 'America/Chicago')::date then
    raise exception 'Enter a payment date that is today or earlier.';
  end if;
  if v_reference is null or length(v_reference) > 300 then
    raise exception 'Enter a payment method and reference (up to 300 characters).';
  end if;
  select payroll_run_id into v_run_id from public.car_concierge_payroll_items where id=p_payroll_item_id;
  if not found then raise exception 'Payroll item not found.'; end if;
  -- Serialize payment recording per run, including concurrent contractor payments.
  select * into v_run from public.car_concierge_payroll_runs where id=v_run_id for update;
  if not found then raise exception 'Payroll run no longer exists.'; end if;
  select * into v_item from public.car_concierge_payroll_items
    where id=p_payroll_item_id and payroll_run_id=v_run.id for update;
  if not found then raise exception 'Payroll item changed. Refresh and review it again.'; end if;
  if v_item.status='paid' then raise exception 'This contractor payment is already recorded.'; end if;
  if v_run.status='paid' then raise exception 'This payroll run is already paid.'; end if;
  if p_expected_amount is null or v_item.gross_pay is distinct from p_expected_amount or v_item.gross_pay <= 0 then
    raise exception 'The payroll amount changed or is not payable. Refresh and review it again.';
  end if;
  v_paid_at := p_paid_date::timestamp at time zone 'America/Chicago';
  update public.car_concierge_payroll_items
    set status='paid', paid_at=v_paid_at, ach_reference=v_reference where id=v_item.id;
  perform public.write_car_concierge_payroll_event(v_run.id,v_item.id,'payroll_item_paid',
    v_item.status,'paid',v_actor,v_role,v_item.gross_pay,'External payment recorded.',
    jsonb_build_object('payment_reference',v_reference,'paid_date',p_paid_date,'recorded_at',now(),'money_sent_by_portal',false));
  select count(*) into v_remaining from public.car_concierge_payroll_items where payroll_run_id=v_run.id and status<>'paid';
  return jsonb_build_object('ok',true,'payroll_item_id',v_item.id,'status','paid','run_paid',v_remaining=0);
end;
$function$;


commit;
