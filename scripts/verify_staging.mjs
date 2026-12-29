import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { readReceipt } from "../supabase/functions/_shared/intake.ts";
import { fields } from "../supabase/functions/delegation-registration/validation.ts";

const url = "https://thospiqlsgtsxzkbpkux.supabase.co";
const origin = "https://manu2w2.github.io";
const publishable = process.env.STAGING_PUBLISHABLE_KEY;
assert.ok(publishable?.startsWith("sb_publishable_"));
async function login(email, file, roles) {
  assert.ok(email && file, "Faltan las credenciales de la cuenta de ensayo");
  const password = await readFile(file, "utf8");
  const response = await fetch(url + "/auth/v1/token?grant_type=password", {
    method: "POST",
    headers: { apikey: publishable, "content-type": "application/json" },
    body: JSON.stringify({ email, password }),
  });
  assert.equal(response.status, 200, "La cuenta de staging debe iniciar sesión");
  const session = await response.json();
  assert.ok(roles.includes(session.user.app_metadata.panel_role), "Rol incorrecto para el ensayo");
  return session.access_token;
}
const token = await login(process.env.STAGING_PANEL_EMAIL ?? "test123@example.com",
  process.env.STAGING_PANEL_PASSWORD_FILE, ["finance", "consultants"]);
const admin = await login(process.env.STAGING_ADMIN_EMAIL, process.env.STAGING_ADMIN_PASSWORD_FILE,
  ["technology", "secretary_general"]);

async function rpc(name, body, authorized = true, expected = 200, session = token) {
  const response = await fetch(url + "/rest/v1/rpc/" + name, {
    method: "POST", headers: { apikey: publishable, "content-type": "application/json",
      ...(authorized ? { authorization: "Bearer " + session } : {}) }, body: JSON.stringify(body),
  });
  const data = response.status === 204 ? null : await response.json();
  if (!authorized) {
    assert.ok([401, 403, 404].includes(response.status));
    return;
  }
  assert.equal(response.status, expected, name + " " + (data?.code ?? ""));
  return data;
}
const snapshot = (view_name) => rpc("staging_panel_snapshot", { view_name });
const action = (operation, subject, input = {}) => rpc("staging_panel_action", { operation, subject, input });

async function changeDelegationState(from, state) {
  const { delegations, revision } = await rpc("staging_registration_settings", {}, true, 200, admin);
  assert.equal(delegations.is_open ? "open" : delegations.upcoming ? "upcoming" : "closed", from);
  await rpc("staging_save_settings", { setting: "delegation", input: { state }, expected: revision }, true, 204, admin);
}

async function internal(path, init = {}, expected = 200, session = token) {
  const response = await fetch(url + "/functions/v1/" + path, {
    ...init, headers: { ...init.headers, authorization: "Bearer " + session },
  });
  const data = await response.json();
  assert.equal(response.status, expected, path + " " + (data.error ?? ""));
  return data;
}
await rpc("staging_panel_snapshot", { view_name: "registros" }, false);
assert.equal((await snapshot("configuracion")).delegations.is_open, true);

async function request(route, operation, init = {}, expected = 200) {
  const response = await fetch(url + "/functions/v1/" + route + "/" + operation, {
    ...init, headers: { ...init.headers, origin },
  });
  const data = await response.json();
  assert.equal(response.status, expected, route + " " + operation + " " + (data.error ?? ""));
  return data;
}

// Imágenes blancas de un píxel para ediciones que no admiten PDF.
const fixtures = {
  pdf: "%PDF-1.5\nComprobante ficticio SMMUN staging\n%%EOF\n",
  jpeg: Buffer.from("/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AVN//2Q==", "base64"),
  png: Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABAQAAAAA3bvkkAAAACklEQVQI12NoAAAAggCB3UNq9AAAAABJRU5ErkJggg==", "base64"),
  webp: Buffer.from("UklGRiQAAABXRUJQVlA4IBgAAAAwAQCdASoBAAEAAgA0JaQAA3AA/vuUAAA=", "base64"),
};

async function receiptFor({ requirements, paymentRevision }) {
  assert.ok(paymentRevision, "Falta la revisión de pago");
  for (const extension of requirements.receiptExtensions) {
    const bytes = fixtures[extension === "jpg" ? "jpeg" : extension];
    if (!bytes) continue;
    const file = new File([bytes], "staging." + extension);
    if (await readReceipt(file, requirements)) return file;
  }
  assert.fail("Ningún comprobante de prueba cumple el formato y el tamaño de la edición");
}

function submit(route, payload, { receipt, key = crypto.randomUUID(), expected = 201 }) {
  const body = new FormData();
  body.set("payload", JSON.stringify(payload));
  if (receipt) body.set("receipt", receipt);
  return request(route, "submit", { method: "POST", headers: { "Idempotency-Key": key }, body }, expected);
}

const faculty = "faculty-registration";
const delegations = "delegation-registration";
const run = crypto.randomUUID().slice(0, 8);
const facultyStatus = await request(faculty, "status");
assert.ok(facultyStatus.open && facultyStatus.unitAmount, "Faculty requiere recepción abierta y tarifa publicada");
const facultyReceipt = await receiptFor(facultyStatus);
const { minRosterSize, minExpansionSize } = facultyStatus.requirements;

// Comprueba las modalidades antes de crear pagos. Vuelve a consultar el cupo al inscribir.
const { individualChoice, pairChoice } = await reservationChoices();
await Promise.all([
  registrationData(1, false), registrationData(2, false),
  registrationData(1, true), registrationData(2, true),
  registrationData(1, false, true),
]);

function roster(size, offset = 0) {
  return Array.from({ length: size }, (_, i) => ({ firstName: "Integrante " + (offset + i + 1), lastName: "Prueba" }));
}

const common = { edition: facultyStatus.edition, unitAmount: facultyStatus.unitAmount,
  consent: true, paymentRevision: facultyStatus.paymentRevision };
// El registro individual y la codelegación oficial usan tres códigos en total.
const initial = { ...common, kind: "initial", roster: roster(Math.max(minRosterSize, 3 - minExpansionSize)),
  contact: { firstName: "Faculty", lastName: "Prueba", email: "faculty@example.invalid",
    phone: "9991234567", institution: "Escuela ficticia " + run, position: "Docente" } };
const initialKey = crypto.randomUUID();
const group = await submit(faculty, initial, { key: initialKey, receipt: facultyReceipt });
assert.equal((await submit(faculty, initial, { key: initialKey, receipt: facultyReceipt, expected: 200 })).folio, group.folio);
const additions = roster(minExpansionSize, initial.roster.length);
const expansion = await submit(faculty, { ...common, kind: "expansion", folio: group.folio, roster: additions },
  { receipt: facultyReceipt });
assert.equal(expansion.folio, group.folio);
const finance = await snapshot("finanzas");
const collective = finance.faculty.filter(row => row.group === group.folio);
assert.equal(collective.length, 2);
const codes = [];
for (const row of collective) {
  const issued = (await action("faculty_approve", row.folio)).codes;
  codes.push(...issued.map(item => item.code));
  assert.equal((await action("faculty_approve", row.folio)).codes.length, 0);
  await rpc("staging_finance_codes", { payment_id: row.folio }, false);
  const saved = await rpc("staging_finance_codes", { payment_id: row.folio });
  assert.equal(saved.length, issued.length);
  assert.ok(issued.every(item => saved.some(entry => entry.name === item.name &&
    entry.code === item.code && entry.status === "Disponible")), "Consulta de códigos por pago");
}
assert.equal(codes.length, initial.roster.length + additions.length);

function person(index, birthDate) {
  const value = Object.fromEntries(Object.keys(fields).map(key => [key, "Prueba"]));
  return Object.assign(value, { firstName: "Staging " + run, lastName: String(index), birthDate,
    email: "delegacion@example.invalid", phone: "9991234567", emergencyPhone: "9997654321",
    level: "Universidad/licenciatura" });
}

async function reservationChoices() {
  const [{ representations }, { committees }] = await Promise.all([snapshot("catalogo"), snapshot("resumen_presentacion")]);
  const occupied = new Map();
  for (const { name, people } of committees) {
    const committee = name.toLowerCase();
    occupied.set(committee, (occupied.get(committee) ?? 0) + people);
  }

  // Las dos codelegaciones deben competir por la misma plaza después de confirmar el registro individual.
  const free = representations.filter(row => row.state === "Libre" && occupied.has(row.committee.toLowerCase()));
  for (const pair of free) {
    const committee = pair.committee.toLowerCase();
    if (!pair.allows_co_delegation || pair.assignment_capacity !== 1 || occupied.get(committee) + 2 > 45) continue;
    const individual = free.find(row => {
      const name = row.committee.toLowerCase();
      return row.id !== pair.id && occupied.get(name) + (name === committee ? 3 : 1) <= 45;
    });
    if (individual) return { individualChoice: individual.id, pairChoice: pair.id };
  }
  assert.fail("Se requieren plazas libres distintas para el registro individual y la prueba de codelegaciones");
}

function preferencesFor({ options, requirements }, preferred) {
  if (preferred) {
    const first = options.find(option => option.id === preferred);
    assert.ok(first, "La representación elegida para el ensayo ya no está disponible");
    options = [first, ...options.filter(option => option.id !== preferred)];
  }
  return [...Map.groupBy(options, option => option.committee)]
    .slice(0, requirements.maxCommitteePreferences)
    .map(([committee, choices]) => ({
      committee, ids: choices.slice(0, committee === "Corte IDH" ? 1 : requirements.maxDelegationPreferences).map(option => option.id),
    }));
}

async function registrationData(count, official, manual = false) {
  const path = "status?people=" + count + "&official=" + official;
  const status = manual ? await internal(delegations + "/manual-" + path) : await request(delegations, path);
  assert.equal(status.state, "open", "Se requiere cupo en " + path);
  assert.equal(status.edition, facultyStatus.edition);
  assert.equal(status.paymentRequired, !official);
  if (!official) assert.ok(status.amount, "Falta la tarifa de " + path);
  const preferred = count === 2 ? pairChoice : individualChoice;
  const preferences = preferencesFor(status, manual ? null : preferred);
  assert.ok(preferences.length);
  if (!manual) assert.equal(preferences[0].ids[0], preferred);
  const { minAge, maxAge } = status.requirements;
  const year = Number(status.startsOn.slice(0, 4));
  const todayYear = Number(new Intl.DateTimeFormat("en-US", { timeZone: "America/Merida", year: "numeric" }).format());
  const age = Math.max(minAge, year - todayYear);
  assert.ok(maxAge == null || age <= maxAge, "No hay una fecha de prueba compatible con la edad requerida");
  const birthDate = String(year - age).padStart(4, "0") + "-01-01";
  const receipt = status.paymentRequired ? await receiptFor(status) : null;
  return { birthDate, receipt, preferences, edition: status.edition, startsOn: status.startsOn, waitlisted: false, amount: status.amount,
    rulesVersion: status.rulesVersion, paymentRevision: status.paymentRevision, consentVersion: status.consentVersion,
    consent: true };
}

async function register(count, officialCodes, index) {
  const { birthDate, receipt, ...data } = await registrationData(count, !!officialCodes.length);
  const payload = { ...data, codes: officialCodes,
    participants: Array.from({ length: count }, (_, offset) => person(index + offset, birthDate)) };
  const key = crypto.randomUUID();
  const entry = await submit(delegations, payload, { key, receipt });
  assert.equal((await submit(delegations, payload, { key, receipt, expected: 200 })).folio, entry.folio);
  if (receipt) await action("participant_approve", entry.folio);
  return { ...entry, payload, receipt };
}

const individual = await register(1, [], 1);
const pair = await register(2, [], 2);
const collectiveIndividual = await register(1, [codes[0]], 4);
const collectivePair = await register(2, codes.slice(1, 3), 5);
for (const row of collective) {
  const saved = await rpc("staging_finance_codes", { payment_id: row.folio });
  assert.ok(saved.every(item => item.status === (codes.slice(0, 3).includes(item.code) ? "Utilizado" : "Disponible")));
}
const invalid = await submit(delegations, collectivePair.payload, { receipt: false, expected: 422 });
assert.equal(invalid.error, "invalid_codes");
await action("reserve", individual.folio, { representation: individualChoice });
await action("confirm", individual.folio, { expected: individualChoice });

const receiptPath = await rpc("staging_panel_receipt_path", { kind: "participant", folio: individual.folio });
assert.ok(receiptPath);
const privateObject = await fetch(url + "/storage/v1/object/public/delegation-receipts/" + receiptPath);
assert.ok(!privateObject.ok, "Un comprobante no debe aceptar lectura pública");
const signReceipt = await fetch(url + "/storage/v1/object/sign/delegation-receipts/" + receiptPath, {
  method: "POST",
  headers: { apikey: publishable, authorization: "Bearer " + token, "content-type": "application/json" },
  body: JSON.stringify({ expiresIn: 60 }),
});
assert.equal(signReceipt.status, 200, "Finanzas debe poder generar un enlace temporal");
const { signedURL } = await signReceipt.json();
assert.equal((await fetch(url + "/storage/v1" + signedURL)).status, 200);

assert.ok((await snapshot("catalogo")).representations.some(row =>
  row.id === pairChoice && row.state === "Libre" && row.assignment_capacity === 1 && row.allows_co_delegation),
  "Cambió la disponibilidad de la plaza elegida para las codelegaciones");
const reservations = await Promise.allSettled([pair, collectivePair].map(entry =>
  action("reserve", entry.folio, { representation: pairChoice })));
assert.equal(reservations.filter(outcome => outcome.status === "fulfilled").length, 1);
const winner = reservations[0].status === "fulfilled" ? pair : collectivePair;
await action("cancel", winner.folio, { reason: "Verificación sintética de liberación" });

const { birthDate, receipt, ...manualData } = await registrationData(1, false, true);
const manualKey = crypto.randomUUID();
const manualBody = new FormData();
manualBody.set("payload", JSON.stringify({ ...manualData, codes: [], participants: [person(9, birthDate)] }));
manualBody.set("receipt", receipt);
let manual;
await changeDelegationState("open", "closed");
try {
  assert.equal((await request(delegations, "status")).open, false);
  const closed = await submit(delegations, individual.payload, { receipt: individual.receipt, expected: 409 });
  assert.ok(closed.error);
  manual = await internal(delegations + "/manual-submit", {
    method: "POST", headers: { "Idempotency-Key": manualKey }, body: manualBody,
  }, 201);
  assert.equal((await request(delegations, "status")).open, false);
} finally {
  await changeDelegationState("closed", "open");
}
assert.equal((await internal("staging-panel-users", {}, 200, admin)).some(user => user.self), true);
const batch = await rpc("staging_panel_batch", {});
assert.ok(batch.examined >= 1);
assert.ok(batch.placed >= 1);
const registrations = await snapshot("registros");
assert.equal(registrations.find(row => row.folio === individual.folio).confirmed, true);
assert.ok([pair, collectiveIndividual, collectivePair].every(entry => registrations.some(row => row.folio === entry.folio)));
console.log(JSON.stringify({ faculty: group.folio, individual: individual.folio, pair: pair.folio,
  collectiveIndividual: collectiveIndividual.folio, collectivePair: collectivePair.folio, manual: manual.folio, batch }));
