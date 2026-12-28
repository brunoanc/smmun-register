import { hash } from "./intake.ts";
import { isRecord } from "./validation.ts";

// These fields and their insertion order reproduce the original JSON fingerprints.
// Only a stored, accepted request can match. Never submit this data for registration.
function trimmed(value: unknown, fields: string[]) {
  if (!isRecord(value)) return null;
  const result: Record<string, string> = {};
  for (const field of fields) {
    const entry = value[field];
    if (typeof entry !== "string") return null;
    result[field] = entry.trim();
  }
  return result;
}

function participant(value: unknown) {
  if (!isRecord(value)) return null;
  const fields = ["firstName", "lastName", "birthDate", "email", "phone", "school", "level"];
  if (typeof value.experience === "string" && ["Ninguno", "1–2", "3–5", "6–10", "Más de 10"].includes(value.experience.trim())) {
    fields.push("experience");
  }
  fields.push("emergencyName", "emergencyRelation", "emergencyPhone", "accessibility", "allergies", "medical");
  if (typeof value.level === "string" && value.level.trim() === "Otro equivalente") fields.push("otherLevel");
  return trimmed(value, fields);
}

export async function legacySignature(value: unknown, faculty: boolean, file: FormDataEntryValue | null) {
  if (!isRecord(value) || typeof file === "string") return null;
  if (faculty) {
    const { edition, unitAmount, privacy, privacyVersion, roster, kind, folio } = value;
    if (!file || !Array.isArray(roster) || !roster.every(name => typeof name === "string")) return null;
    const base = { edition, unitAmount, privacy, privacyVersion, roster: roster.map(name => name.trim()), kind };
    const data = kind === "expansion" && typeof folio === "string"
      ? { ...base, folio: folio.toLowerCase() }
      : { ...base, contact: trimmed(value.contact, ["firstName", "lastName", "email", "phone", "institution", "position"]) };
    return hash(JSON.stringify([data, await hash(new Uint8Array(await file.arrayBuffer()))]));
  }
  const { participants, preferences, codes, responsible, startsOn, waitlisted, amount, rulesVersion,
    privacyVersion, consentVersion, rules, privacy, accuracy, medicalConsent, guardian } = value;
  if (!Array.isArray(participants) || participants.length > 2 || !Array.isArray(preferences) || preferences.length > 3 ||
      !Array.isArray(codes) || codes.length > 2 || !codes.every(code => typeof code === "string")) return null;
  const data = {
    participants: participants.map(participant),
    preferences: preferences.map(choice => isRecord(choice) ? { committee: choice.committee, ids: choice.ids } : null),
    responsible, startsOn, waitlisted, amount, rulesVersion, privacyVersion, consentVersion,
    rules, privacy, accuracy, medicalConsent, guardian,
  };
  const digests = await Promise.all(codes.map(hash));
  const receipt = file ? await hash(new Uint8Array(await file.arrayBuffer())) : null;
  return hash(JSON.stringify([data, digests, receipt]));
}
