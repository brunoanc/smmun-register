import { headerPng } from "./header.ts";

const headerId = "smmun-2027-header";
// Keep in sync with siteConfig.contactos.whatsapp in smmun-frontend/src/lib/data/site.ts.
const whatsappMessage = `Hola, mi *nombre* es:

*Tengo dudas sobre:*
[] Delegación oficial
[] Datos personales
[] Comités y/o países
[] Proceso de pago
`;
const whatsappUrl = `https://wa.me/529991110171?text=${encodeURIComponent(whatsappMessage)}`;

export type Job = {
  id: string; attempt: number; folio: string; recipient: string;
  kind: "registration" | "faculty" | "assignment" | "approval" | "resend" | "finance";
  participants?: { name: string; school?: string; level?: string }[];
  preferences?: { committee: string; options: string[] }[];
  institution?: string; official?: boolean; contactName?: string; position?: string; payment?: string;
  people?: number; operation?: string; waitlisted?: boolean; correction?: boolean; paid?: boolean;
  committee?: string; representation?: string; codes?: { name: string; code: string }[];
};

function escape(value: string) {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

function copy(job: Job): [string, string, string] {
  switch (job.kind) {
    case "finance": return [job.operation === "expansion" ? "Ampliación por revisar" : "Nuevo registro de Faculty",
      "Hay un pago pendiente de revisión en Finanzas.",
      "Busca el folio del grupo en el panel y verifica el comprobante antes de aprobar el pago."];
    case "registration": return job.waitlisted
      ? ["Registro en lista de espera", "Gracias por inscribirte. Tu solicitud está en lista de espera.",
        "Si se libera un lugar y se confirma tu asignación, te avisaremos por correo."]
      : [job.participants?.length === 2 ? "Registro de codelegación recibido" : "Registro recibido", "¡Gracias por inscribirte al SMMUN 2027! Recibimos tu solicitud.",
        "Tu asignación aún está pendiente. Cuando se confirme, te enviaremos por correo tu comité y representación."];
    case "faculty": return [job.operation === "expansion" ? "Ampliación recibida" : "Registro de Faculty recibido",
      (job.operation === "expansion" ? "Hemos recibido su solicitud de ampliación." : "Le agradecemos el registro de su delegación en SMMUN 2027.") +
        (job.paid ? " Su pago ha sido aprobado." : " La Secretaría de Finanzas está revisando su pago."),
      "Le solicitamos que conserve el folio del grupo para futuras ampliaciones. " + (job.paid
        ? "Los códigos de registro se envían por separado." : "Una vez aprobado el pago, le enviaremos los códigos de registro por correo electrónico.")];
    case "assignment": return [job.correction ? "Actualización de tu asignación" : "Asignación confirmada",
      job.correction ? "Tu asignación cambió. Estos datos sustituyen a los anteriores." : "Esta es tu asignación oficial para SMMUN 2027.",
      "Guarda este correo para consultar tu comité y representación."];
    case "approval": return ["Pago aprobado", "Le confirmamos que su pago ha sido aprobado. A continuación encontrará los códigos de registro correspondientes a este pago.",
      "Le pedimos que entregue cada código únicamente a su titular para que pueda completar su registro."];
    case "resend": return ["Códigos disponibles del grupo", "Le reenviamos los códigos que aún están disponibles para su delegación, incluidos los de las ampliaciones.",
      "Los códigos son los mismos que recibió anteriormente. Por favor, comparta cada código únicamente con su titular."];
  }
}

export function message(job: Job) {
  const [title, intro, instructions] = copy(job);
  const internal = job.kind === "finance";
  const group = job.kind !== "registration" && job.kind !== "assignment";
  const rows: [string, string, boolean?][] = [[group ? "Folio del grupo" : "Folio", job.folio, true]];
  if (job.kind === "registration" && job.participants?.length) {
    rows.push(["Modalidad", job.participants.length === 2 ? "Codelegación" : "Individual"],
      ["Delegación oficial", job.official ? job.institution || "Sí" : "No"]);
    job.participants.forEach((person, i) => {
      const info = [person.name, person.school, person.level].filter(Boolean).join(" · ");
      if (info) rows.push(["Participante " + (i + 1), info]);
    });
    job.preferences?.forEach(({ committee, options }, i) => {
      rows.push(["Preferencia " + (i + 1) + " · " + committee,
        options.map((name, rank) => (rank + 1) + ". " + name).join("\n") || "Sin opciones registradas"]);
    });
  }
  if (group && job.institution) rows.push(["Institución", job.institution]);
  if (job.kind === "faculty") rows.push(["Integrantes en esta solicitud", String(job.people)]);
  if (job.kind === "faculty" && job.contactName) {
    rows.push(["Responsable", [job.contactName, job.position].filter(Boolean).join(" · ")]);
  }
  if (internal) rows.push(["Solicitud de pago", job.payment!, true], ["Integrantes", String(job.people)]);
  if (job.kind === "assignment") rows.push(["Comité", job.committee!], ["Representación", job.representation!]);
  if (job.kind === "approval" || job.kind === "resend") {
    for (const item of job.codes ?? []) rows.push([item.name, item.code, true]);
  }
  const footer = internal ? "Aviso interno de Finanzas. No lo reenvíes." :
    group ? "Si tiene alguna duda, puede responder a este correo o escribirnos por WhatsApp. Con gusto le atenderemos." :
    "¿Tienes dudas? Responde a este correo o escríbenos por WhatsApp.";
  const links = internal ? [] : [["WhatsApp", whatsappUrl],
    ["Instagram", "https://instagram.com/smmunoficial"], ["Facebook", "https://facebook.com/smmunoficial"]];
  const text = [title, intro, ...rows.map(([label, value]) => label + ": " + value), instructions, footer,
    ...links.map(([label, href]) => label + ": " + href), "SMMUN 2027 · Our Spark · https://smmun.com"].join("\n\n");
  const social = links.map(([label, href]) =>
    `<a style="display:inline-block;padding:10px 14px 0 0;color:white" href="${href}">${label}</a>`).join("");
  const details = rows.map(([label, value, code]) =>
    `<tr><td bgcolor="#f1f6fb" style="padding:12px 16px;font:16px/24px Helvetica,'Helvetica Neue',Arial,sans-serif;color:#190f5b;border-bottom:6px solid #ffffff;border-left:3px solid #00608a;overflow-wrap:anywhere"><strong style="color:#00608a">${escape(label)}</strong><br><span style="font-size:16px;${code ? "font-family:monospace;word-break:break-all" : ""}">${escape(value).replaceAll("\n", "<br>")}</span></td></tr>`).join("");
  const html = `<!doctype html><html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="margin:0;padding:0;background-color:#f1f6fb">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#f1f6fb"><tr><td align="center">
<!--[if mso]><table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0"><tr><td><![endif]-->
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#ffffff" style="max-width:600px;table-layout:fixed;text-align:left">
<tr><td bgcolor="#190f5b" align="center" style="color:#ffffff;font:bold 20px/32px Helvetica,'Helvetica Neue',Arial,sans-serif">
<img src="cid:${headerId}" alt="SMMUN 2027 · Our Spark" width="600" style="display:block;width:100%;max-width:600px;height:auto;border:0;color:#ffffff">
</td></tr>
<tr><td style="padding:24px 20px;color:#190f5b;font:16px/24px Helvetica,'Helvetica Neue',Arial,sans-serif">
<h1 style="margin:0 0 16px;font:bold 24px/30px Helvetica,'Helvetica Neue',Arial,sans-serif">${title}</h1>
<p style="margin:0 0 16px">${intro}</p>
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" style="table-layout:fixed">${details}</table>
<p style="margin:12px 0 0">${instructions}</p></td></tr>
<tr><td bgcolor="#00608a" style="padding:20px;color:#ffffff;font:15px/23px Helvetica,'Helvetica Neue',Arial,sans-serif">${footer}<div>${social}</div></td></tr>
<tr><td style="padding:16px 20px;color:#190f5b;font:14px/21px Helvetica,'Helvetica Neue',Arial,sans-serif">Modelo de Naciones Unidas del Sureste Mexicano<br><a style="color:#00608a" href="https://smmun.com">smmun.com</a></td></tr>
</table>
<!--[if mso]></td></tr></table><![endif]-->
</td></tr></table></body></html>`;
  return { key: "smmun/" + job.id, to: job.recipient, subject: "SMMUN 2027 · " + title, text, html };
}

export function allowed(address: string, mode: string, list: string) {
  if (!/^[^\s@,;<>]+@[^\s@,;<>]+\.[^\s@,;<>]+$/.test(address)) return false;
  return mode === "live" || (mode === "test" &&
    list.split(",").some(entry => entry.trim().toLowerCase() === address.toLowerCase()));
}

export async function sendReceipt(job: Job, config: { mode: string; list: string; sender: string; apiKey: string }, send = fetch) {
  if (!allowed(job.recipient, config.mode, config.list)) return { state: "blocked", reason: "recipient" };
  const { key, to, subject, text, html } = message(job);
  const sent = await send("https://api.resend.com/emails", {
    method: "POST", signal: AbortSignal.timeout(7000),
    headers: { Authorization: "Bearer " + config.apiKey, "Content-Type": "application/json", "Idempotency-Key": key },
    body: JSON.stringify({ from: config.sender, to: [to], subject, text, html,
      attachments: [{ filename: "smmun-2027.png", content_type: "image/png", content_id: headerId, content: headerPng }],
    }),
  }).catch(() => undefined);
  if (!sent) return { state: "pending", reason: "network" };
  if (sent.ok) {
    const data = await sent.json().catch(() => null);
    return typeof data?.id === "string" && data.id ? { state: "accepted", provider: data.id }
      : { state: "review", reason: "missing_id" };
  }
  const transient = sent.status >= 500 || [408, 429].includes(sent.status);
  return { state: transient ? "pending" : sent.status === 409 ? "review" : "failed", reason: "http_" + sent.status };
}
