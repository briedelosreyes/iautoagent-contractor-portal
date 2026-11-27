import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@^2";

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-calendar-worker-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const PORTAL_URL = "https://portal.iautoagent.com/";
const DEFAULT_BATCH_SIZE = 10;
const MAX_BATCH_SIZE = 50;
const LEASE_MINUTES = 5;

type QueueAction = "create" | "update" | "cancel";
type QueueAudience =
  | "assignment_concierge"
  | "assignment_client"
  | "appointment_client"
  | "appointment_concierge";

interface QueueJob {
  id: string;
  assignment_id: string;
  appointment_id: string | null;
  target_type: "assignment" | "appointment";
  audience: QueueAudience;
  desired_action: QueueAction;
  queue_status: string;
  enqueue_version: number;
  claimed_version: number | null;
  attempt_count: number;
  max_attempts: number;
  locked_by: string | null;
  lease_expires_at: string | null;
}

interface AppsScriptResponse {
  ok?: boolean;
  event_id?: string;
  event_title?: string;
  event_url?: string;
  calendar_id?: string;
  cancelled?: boolean;
  already_missing?: boolean;
  duplicate_prevented?: boolean;
  existing_event?: boolean;
  recreated_event?: boolean;
  updated_event?: boolean;
  error?: string;
}

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...CORS_HEADERS,
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function cleanString(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  const result = String(value).trim();
  return result || null;
}

function requireString(value: unknown, fieldName: string): string {
  const result = cleanString(value);
  if (!result) throw new Error(`Missing required value: ${fieldName}`);
  return result;
}

function normalizeEmail(value: unknown): string | null {
  const email = cleanString(value);
  return email ? email.toLowerCase() : null;
}

function requireEmail(value: unknown, fieldName: string): string {
  const email = normalizeEmail(value);
  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    throw new Error(`A valid ${fieldName} is required.`);
  }
  return email;
}

function uniqueEmails(values: unknown[]): string[] {
  return Array.from(
    new Set(
      values
        .map((value) => normalizeEmail(value))
        .filter((value): value is string => Boolean(value)),
    ),
  );
}

function removeEmail(emails: string[], excludedEmail: string | null): string[] {
  if (!excludedEmail) return emails;
  return emails.filter((email) => email !== excludedEmail);
}

function assignmentTypeLabel(value: string): string {
  const labels: Record<string, string> = {
    photos_video: "Photos & Video",
    showing: "Showing",
    closing: "Closing",
    mail: "Mailing Checks",
    miscellaneous: "Miscellaneous Tasks",
  };
  return labels[value] || value;
}

function appointmentTypeLabel(value: string): string {
  const labels: Record<string, string> = {
    pickup: "Pick Up",
    showing: "Showing",
    dropoff: "Drop Off",
    photos_video: "Photos & Video",
    mail: "Mailing Checks",
    miscellaneous: "Miscellaneous Tasks",
  };
  return labels[value] || value;
}

function appendLine(lines: string[], label: string, value: unknown): void {
  const result = cleanString(value);
  if (result) lines.push(`${label}: ${result}`);
}

function appendSection(lines: string[], title: string): void {
  if (lines.length > 0) lines.push("");
  lines.push(title.toUpperCase());
}

function createAdminClient() {
  return createClient(
    requireString(Deno.env.get("SUPABASE_URL"), "SUPABASE_URL"),
    requireString(
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY"),
      "SUPABASE_SERVICE_ROLE_KEY",
    ),
    {
      auth: {
        autoRefreshToken: false,
        persistSession: false,
        detectSessionInUrl: false,
      },
    },
  );
}

function authorizeWorker(req: Request): void {
  const configuredSecret = requireString(
    Deno.env.get("CALENDAR_WORKER_SECRET"),
    "CALENDAR_WORKER_SECRET",
  );
  const suppliedSecret = cleanString(
    req.headers.get("x-calendar-worker-secret"),
  );

  if (!suppliedSecret || suppliedSecret !== configuredSecret) {
    throw new Error("Unauthorized calendar worker request.");
  }
}

async function callAppsScript(
  payload: Record<string, unknown>,
): Promise<AppsScriptResponse> {
  const webAppUrl = requireString(
    Deno.env.get("GOOGLE_CALENDAR_WEB_APP_URL"),
    "GOOGLE_CALENDAR_WEB_APP_URL",
  );
  const secret = requireString(
    Deno.env.get("GOOGLE_CALENDAR_SYNC_SECRET"),
    "GOOGLE_CALENDAR_SYNC_SECRET",
  );

  const response = await fetch(webAppUrl, {
    method: "POST",
    redirect: "follow",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ secret, ...payload }),
  });

  const responseText = await response.text();
  let result: AppsScriptResponse;

  try {
    result = JSON.parse(responseText) as AppsScriptResponse;
  } catch {
    throw new Error(
      `Apps Script returned invalid JSON. HTTP ${response.status}.`,
    );
  }

  if (!response.ok || result.ok !== true) {
    throw new Error(
      result.error || `Apps Script request failed. HTTP ${response.status}.`,
    );
  }

  return result;
}

async function getAssignmentBundle(
  admin: any,
  assignmentId: string,
  action: QueueAction,
) {
  const { data: assignment, error: assignmentError } = await admin
    .from("car_concierge_assignments")
    .select("*")
    .eq("id", assignmentId)
    .single();

  if (assignmentError) {
    throw new Error(`Assignment retrieval failed: ${assignmentError.message}`);
  }

  if (assignment.is_deleted === true && action !== "cancel") {
    throw new Error("The assignment is archived.");
  }

  const { data: appointments, error: appointmentError } = await admin
    .from("car_concierge_assignment_appointments")
    .select("*")
    .eq("assignment_id", assignmentId)
    .order("sequence_number", { ascending: true });

  if (appointmentError) {
    throw new Error(`Appointment retrieval failed: ${appointmentError.message}`);
  }

  const profileIds = Array.from(
    new Set(
      [
        assignment.concierge_id,
        assignment.scheduled_by_profile_id,
        assignment.client_services_director_profile_id,
        assignment.accepted_by_profile_id,
      ].filter(Boolean),
    ),
  );

  const profileResult = profileIds.length
    ? await admin
      .from("profiles")
      .select("id, full_name, email, role, active, archived_at")
      .in("id", profileIds)
    : { data: [], error: null };

  if (profileResult.error) {
    throw new Error(
      `Related profile retrieval failed: ${profileResult.error.message}`,
    );
  }

  const profileMap = new Map<string, any>();
  for (const profile of profileResult.data || []) {
    profileMap.set(profile.id, profile);
  }

  let listingAgent: any = null;
  if (assignment.listing_agent_id) {
    const { data, error } = await admin
      .from("car_concierge_listing_agents")
      .select("*")
      .eq("id", assignment.listing_agent_id)
      .single();

    if (error) {
      throw new Error(`Listing Agent retrieval failed: ${error.message}`);
    }
    listingAgent = data;
  }

  let showingDetails: any = null;
  if (assignment.assignment_type_code === "showing") {
    const { data, error } = await admin
      .from("car_concierge_showing_details")
      .select("*")
      .eq("assignment_id", assignmentId)
      .maybeSingle();

    if (error) {
      throw new Error(`Showing details retrieval failed: ${error.message}`);
    }
    showingDetails = data;
  }

  let closingDetails: any = null;
  if (assignment.assignment_type_code === "closing") {
    const { data, error } = await admin
      .from("car_concierge_closing_details")
      .select("*")
      .eq("assignment_id", assignmentId)
      .maybeSingle();

    if (error) {
      throw new Error(`Closing details retrieval failed: ${error.message}`);
    }
    closingDetails = data;
  }

  return {
    assignment,
    appointments: appointments || [],
    concierge: profileMap.get(assignment.concierge_id) || null,
    scheduler: profileMap.get(assignment.scheduled_by_profile_id) || null,
    director:
      profileMap.get(assignment.client_services_director_profile_id) || null,
    listingAgent,
    showingDetails,
    closingDetails,
  };
}

function buildClientTitle(bundle: any, appointment: any): string {
  return requireString(
    appointment.client_event_title ||
      `${appointmentTypeLabel(appointment.appointment_type)} - ${
        bundle.assignment.vehicle || bundle.assignment.title || "iAutoAgent"
      }`,
    "client event title",
  );
}

function buildClientDescription(bundle: any, appointment: any): string {
  const lines: string[] = ["iAutoAgent Appointment", ""];
  appendLine(
    lines,
    "Appointment",
    appointmentTypeLabel(appointment.appointment_type),
  );
  appendLine(lines, "Vehicle", bundle.assignment.vehicle);
  if (cleanString(appointment.client_event_notes)) {
    lines.push("", appointment.client_event_notes);
  }
  return lines.join("\n");
}

function buildConciergeTitle(bundle: any, appointment: any): string {
  const conciergeName = cleanString(bundle.concierge?.full_name) ||
    "Car Concierge";
  const subject = cleanString(bundle.assignment.vehicle) ||
    cleanString(bundle.assignment.title) ||
    assignmentTypeLabel(bundle.assignment.assignment_type_code);

  return [
    conciergeName,
    "iAutoAgent",
    appointmentTypeLabel(appointment.appointment_type),
    subject,
  ].filter(Boolean).join(" ");
}

function buildConciergeDescription(bundle: any, appointment: any): string {
  const lines: string[] = [];

  appendSection(lines, "Assignment");
  appendLine(lines, "Assignment Number", bundle.assignment.assignment_number);
  appendLine(
    lines,
    "Assignment Type",
    assignmentTypeLabel(bundle.assignment.assignment_type_code),
  );
  appendLine(
    lines,
    "Appointment",
    appointmentTypeLabel(appointment.appointment_type),
  );
  appendLine(lines, "Vehicle", bundle.assignment.vehicle);

  appendSection(lines, "Contact");
  appendLine(lines, "Name", appointment.contact_name);
  appendLine(lines, "Company", appointment.contact_company);
  appendLine(lines, "Phone", appointment.contact_phone);
  appendLine(lines, "Email", appointment.contact_email);
  appendLine(lines, "Location", appointment.location);

  if (bundle.assignment.assignment_type_code === "showing") {
    const pickup = bundle.appointments.find(
      (item: any) => item.sequence_number === 1,
    );

    if (appointment.appointment_type === "pickup") {
      appendSection(lines, "Pick Up Instructions");
      lines.push(
        "Pick up the vehicle from the Seller and proceed to the scheduled Showing.",
      );
    }

    if (appointment.appointment_type === "showing") {
      appendSection(lines, "Showing Contact");
      appendLine(lines, "Lead", appointment.contact_name);
      appendLine(lines, "Lead Phone", appointment.contact_phone);
      appendLine(lines, "Lead Email", appointment.contact_email);
      appendLine(
        lines,
        "Lead's Current Vehicle",
        bundle.showingDetails?.lead_current_vehicle,
      );

      appendSection(lines, "Listing Agent");
      appendLine(lines, "Call Listing Agent", bundle.listingAgent?.full_name);
      appendLine(lines, "Listing Agent Phone", bundle.listingAgent?.phone);

      appendSection(lines, "Assumption of Liability");
      lines.push("https://www.iautoagent.com/assumption-of-liability-form");

      appendSection(lines, "After the Showing");
      appendLine(lines, "Return Vehicle To", pickup?.contact_name);
      appendLine(lines, "Seller Phone", pickup?.contact_phone);
      appendLine(lines, "Return Address", pickup?.location);
      lines.push("", "Return the vehicle before ending the assignment.");
    }
  }

  if (bundle.assignment.assignment_type_code === "closing") {
    appendSection(lines, "Closing Instructions");
    appendLine(lines, "Program", bundle.closingDetails?.program_type);
    appendLine(
      lines,
      "Seller Needs Title Assistance",
      bundle.closingDetails?.seller_needs_title_assistance === true
        ? "Yes"
        : bundle.closingDetails?.seller_needs_title_assistance === false
        ? "No"
        : null,
    );
    appendLine(lines, "Dealer Number", bundle.closingDetails?.dealer_number);
  }

  if (cleanString(appointment.concierge_event_notes)) {
    appendSection(lines, "Additional Instructions");
    lines.push(appointment.concierge_event_notes);
  }

  appendSection(lines, "Contractor Portal");
  lines.push(PORTAL_URL, "");
  lines.push(
    "Use Start Assignment and End Assignment in the portal. Scheduled calendar times do not determine pay.",
  );

  return lines.join("\n");
}

function buildClientGuests(bundle: any, appointment: any): string[] {
  const contactEmail = requireEmail(
    appointment.contact_email,
    "client contact email",
  );
  const directorEmail = requireEmail(
    bundle.director?.email,
    "Client Services Director email",
  );

  const candidates: string[] = [contactEmail, directorEmail];

  if (
    bundle.assignment.assignment_type_code === "showing" ||
    bundle.assignment.assignment_type_code === "closing"
  ) {
    candidates.push(
      requireEmail(bundle.listingAgent?.email, "Listing Agent email"),
    );
  }

  const organizerEmail =
    appointment.client_event_organizer_type === "listing_agent"
      ? requireEmail(bundle.listingAgent?.email, "Listing Agent email")
      : directorEmail;

  return removeEmail(uniqueEmails(candidates), organizerEmail);
}

function buildConciergeGuests(bundle: any): string[] {
  return [requireEmail(bundle.concierge?.email, "Car Concierge email")];
}

function appointmentFieldMap(audience: QueueAudience) {
  if (audience === "appointment_client") {
    return {
      status: "client_calendar_sync_status",
      error: "client_calendar_sync_error",
      lastSynced: "client_calendar_last_synced_at",
      inviteSent: "client_calendar_invite_sent_at",
      eventId: "client_google_event_id",
      calendarId: "client_google_calendar_id",
    };
  }

  return {
    status: "concierge_calendar_sync_status",
    error: "concierge_calendar_sync_error",
    lastSynced: "concierge_calendar_last_synced_at",
    inviteSent: "concierge_calendar_invite_sent_at",
    eventId: "concierge_google_event_id",
    calendarId: "concierge_google_calendar_id",
  };
}

async function readCurrentQueueJob(admin: any, queueId: string) {
  const { data, error } = await admin
    .from("car_concierge_calendar_sync_queue")
    .select("*")
    .eq("id", queueId)
    .single();

  if (error) {
    throw new Error(`Queue state retrieval failed: ${error.message}`);
  }
  return data as QueueJob;
}

function isSuperseded(job: QueueJob): boolean {
  return Number(job.enqueue_version) > Number(job.claimed_version || 0);
}

async function completeJob(
  admin: any,
  queueId: string,
  workerId: string,
  payload: Record<string, unknown>,
) {
  const { data, error } = await admin.rpc(
    "complete_car_concierge_calendar_sync_job",
    {
      p_queue_id: queueId,
      p_worker_id: workerId,
      p_result_payload: payload,
    },
  );

  if (error) {
    throw new Error(`Queue completion failed: ${error.message}`);
  }
  return data;
}

async function failJob(
  admin: any,
  queueId: string,
  workerId: string,
  errorMessage: string,
  payload: Record<string, unknown>,
  retryable: boolean,
) {
  const { data, error } = await admin.rpc(
    "fail_car_concierge_calendar_sync_job",
    {
      p_queue_id: queueId,
      p_worker_id: workerId,
      p_error: errorMessage,
      p_result_payload: payload,
      p_retryable: retryable,
    },
  );

  if (error) {
    throw new Error(`Queue failure state could not be saved: ${error.message}`);
  }
  return data;
}

async function processAppointmentJob(
  admin: any,
  job: QueueJob,
  workerId: string,
): Promise<Record<string, unknown>> {
  if (!job.appointment_id) {
    throw new Error("Appointment queue job is missing appointment_id.");
  }

  const bundle = await getAssignmentBundle(admin, job.assignment_id, job.desired_action);
  const appointment = bundle.appointments.find(
    (item: any) => item.id === job.appointment_id,
  );

  if (!appointment) {
    throw new Error("The queued appointment no longer exists.");
  }

  if (job.desired_action !== "cancel" &&
      !["accepted", "in_progress"].includes(bundle.assignment.status)) {
    const payload = {skipped:true,reason:"Assignment is no longer active for calendar delivery."};
    await completeJob(admin, job.id, workerId, payload);
    return {ok:true,queue_id:job.id,...payload};
  }
  const isClient = job.audience === "appointment_client";
  const fields = appointmentFieldMap(job.audience);
  const currentEventId = cleanString(appointment[fields.eventId]);
  const calendarId = isClient
    ? requireString(
      appointment.client_event_organizer_calendar_id,
      "client event organizer calendar ID",
    )
    : cleanString(appointment[fields.calendarId]);

  const eventTitle = isClient
    ? buildClientTitle(bundle, appointment)
    : buildConciergeTitle(bundle, appointment);
  const eventDescription = isClient
    ? buildClientDescription(bundle, appointment)
    : buildConciergeDescription(bundle, appointment);
  const guestEmails = isClient
    ? buildClientGuests(bundle, appointment)
    : buildConciergeGuests(bundle);

  const sendUpdates = job.desired_action === "update" ? "none" : "all";
  const startedAt = Date.now();

  const result = await callAppsScript({
    operation: "sync_appointment",
    action: job.desired_action,
    invite_type: isClient ? "client" : "concierge",
    assignment_id: bundle.assignment.id,
    assignment_number: bundle.assignment.assignment_number,
    appointment_id: appointment.id,
    appointment_type: appointment.appointment_type,
    calendar_id: calendarId,
    event_id: currentEventId,
    event_title: eventTitle,
    event_description: eventDescription,
    scheduled_start_at: appointment.scheduled_start_at,
    scheduled_end_at: appointment.scheduled_end_at,
    location: appointment.location,
    guest_emails: guestEmails,
    send_updates: sendUpdates,
    create_google_meet: false,
    conference_data: null,
  });

  const latestQueue = await readCurrentQueueJob(admin, job.id);
  const superseded = isSuperseded(latestQueue);
  const synchronizedAt = new Date().toISOString();

  if (job.desired_action !== "cancel" && !result.event_id) {
    throw new Error("Apps Script did not return a Google Calendar event ID.");
  }

  if (job.desired_action === "create" && superseded) {
    const preservationUpdate: Record<string, unknown> = {
      [fields.eventId]: result.event_id,
      [fields.error]: null,
    };

    // Calendar ownership is immutable once established. Only populate the
    // calendar ID on the first successful creation when the row is blank.
    if (!cleanString(appointment[fields.calendarId])) {
      preservationUpdate[fields.calendarId] = result.calendar_id || calendarId;
    }

    if (!appointment[fields.inviteSent]) {
      preservationUpdate[fields.inviteSent] = synchronizedAt;
    }

    const { error } = await admin
      .from("car_concierge_assignment_appointments")
      .update(preservationUpdate)
      .eq("id", appointment.id);

    if (error) {
      throw new Error(
        `Created event could not be preserved after a newer edit: ${error.message}`,
      );
    }
  } else if (!superseded) {
    const updates: Record<string, unknown> = {
      [fields.error]: null,
      [fields.lastSynced]: synchronizedAt,
      [fields.status]: job.desired_action === "cancel"
        ? "cancelled"
        : "synced",
    };

    if (job.desired_action !== "cancel") {
      updates[fields.eventId] = result.event_id;

      // Never rewrite an established calendar ID during updates or retries.
      // This preserves the organizer/calendar lock after work has started.
      if (!cleanString(appointment[fields.calendarId])) {
        updates[fields.calendarId] = result.calendar_id || calendarId;
      }

      if (!appointment[fields.inviteSent]) {
        updates[fields.inviteSent] = synchronizedAt;
      }
    }

    const { error } = await admin
      .from("car_concierge_assignment_appointments")
      .update(updates)
      .eq("id", appointment.id);

    if (error) {
      throw new Error(
        `Google Calendar succeeded, but the appointment could not be updated: ${error.message}`,
      );
    }
  }

  const payload = {
    action: job.desired_action,
    audience: job.audience,
    appointment_id: appointment.id,
    calendar_id: result.calendar_id || calendarId,
    event_id: result.event_id || currentEventId,
    send_updates: sendUpdates,
    superseded,
    duplicate_prevented: result.duplicate_prevented === true,
    recreated_event: result.recreated_event === true,
    already_missing: result.already_missing === true,
    execution_duration_ms: Date.now() - startedAt,
  };

  const queueResult = await completeJob(admin, job.id, workerId, payload);

  return {
    ok: true,
    queue_id: job.id,
    ...payload,
    queue_status: queueResult?.queue_status,
  };
}

async function processJob(
  admin: any,
  job: QueueJob,
  workerId: string,
): Promise<Record<string, unknown>> {
  try {
    if (job.target_type === "assignment") {
      const payload = {
        ignored: true,
        reason:
          "Legacy assignment-level calendar target. Appointment events are the authoritative calendar records.",
        target_type: job.target_type,
        audience: job.audience,
      };
      const queueResult = await completeJob(admin, job.id, workerId, payload);
      return {
        ok: true,
        queue_id: job.id,
        ...payload,
        queue_status: queueResult?.queue_status,
      };
    }

    return await processAppointmentJob(admin, job, workerId);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    const lower = message.toLowerCase();
    const retryable = !(
      lower.includes("missing appointment_id") ||
      lower.includes("no longer exists") ||
      lower.includes("archived") ||
      lower.includes("valid client contact email") ||
      lower.includes("valid client services director email") ||
      lower.includes("valid listing agent email") ||
      lower.includes("valid car concierge email") ||
      lower.includes("missing required value")
    );

    try {
      const queueResult = await failJob(
        admin,
        job.id,
        workerId,
        message,
        {
          target_type: job.target_type,
          audience: job.audience,
          desired_action: job.desired_action,
          appointment_id: job.appointment_id,
        },
        retryable,
      );

      return {
        ok: false,
        queue_id: job.id,
        error: message,
        retryable,
        queue_status: queueResult?.queue_status,
      };
    } catch (queueError) {
      return {
        ok: false,
        queue_id: job.id,
        error: message,
        queue_update_error: queueError instanceof Error
          ? queueError.message
          : String(queueError),
      };
    }
  }
}

async function handler(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: CORS_HEADERS });
  }

  if (req.method !== "POST") {
    return jsonResponse(
      { ok: false, error: "Method not allowed. Use POST." },
      405,
    );
  }

  try {
    authorizeWorker(req);

    let body: Record<string, unknown> = {};
    try {
      body = await req.json();
    } catch {
      body = {};
    }

    // Restoring the worker must not replay historical invitations accidentally.
    // First inspect the backlog; explicitly opt in after reconciling stale work.
    if (body.execute !== true) {
      const { data, error } = await createAdminClient()
        .from("car_concierge_calendar_sync_queue")
        .select("queue_status,desired_action,target_type,audience")
        .in("queue_status", ["queued", "retry_wait", "processing"]);
      if (error) throw new Error(error.message);
      return jsonResponse({ok:true,dry_run:true,queued_jobs:data || [],
        message:"No invitations sent. Reconcile the backlog before requesting execute:true."});
    }
    const requestedLimit = Number(body.limit ?? DEFAULT_BATCH_SIZE);
    const limit = Number.isFinite(requestedLimit)
      ? Math.min(Math.max(Math.trunc(requestedLimit), 1), MAX_BATCH_SIZE)
      : DEFAULT_BATCH_SIZE;

    const workerId = `calendar-sync-worker:${crypto.randomUUID()}`;
    const admin = createAdminClient();

    const { data: jobs, error: claimError } = await admin.rpc(
      "claim_car_concierge_calendar_sync_jobs",
      {
        p_worker_id: workerId,
        p_limit: limit,
        p_lease_minutes: LEASE_MINUTES,
      },
    );

    if (claimError) {
      throw new Error(`Queue claim failed: ${claimError.message}`);
    }

    const claimedJobs = (jobs || []) as QueueJob[];
    const results: Record<string, unknown>[] = [];

    for (const job of claimedJobs) {
      results.push(await processJob(admin, job, workerId));
    }

    const succeeded = results.filter((result) => result.ok === true).length;
    const failed = results.length - succeeded;

    return jsonResponse({
      ok: failed === 0,
      worker_id: workerId,
      claimed: claimedJobs.length,
      succeeded,
      failed,
      processed_at: new Date().toISOString(),
      results,
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    console.error("Calendar sync worker error:", message);

    const status = message.toLowerCase().includes("unauthorized") ? 401 : 500;
    return jsonResponse(
      { ok: false, error: message, processed_at: new Date().toISOString() },
      status,
    );
  }
}

Deno.serve(handler);