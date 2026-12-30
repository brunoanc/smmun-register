import assert from "node:assert/strict";
import test from "node:test";
import { message, sendReceipt } from "./mail.ts";

const job = { id: "test", folio: "folio", recipient: "uno@example.test", kind: "registration" };
const config = { mode: "test", list: " DOS@example.test, uno@example.test", apiKey: "test", sender: "test@example.test" };

test("la lista se aplica por dirección, incluso para reenvíos y reintentos", async () => {
  let calls = 0;
  const send = async () => { calls++; return Response.json({ id: "ok" }); };
  for (const recipient of ["otro@example.test", "uno@example.test,otro@example.test", "", "uno@example.test\nCC:otro@example.test"]) {
    assert.equal((await sendReceipt({ ...job, kind: "resend", recipient, attempt: 3 }, config, send)).state, "blocked");
  }
  await sendReceipt(job, { ...config, list: "" }, send);
  await sendReceipt(job, { ...config, mode: "" }, send);
  assert.equal(calls, 0);
  await sendReceipt(job, config, send);
  assert.equal(calls, 1);
});

test("lista de espera, asignaciones y códigos legibles sin cargar imágenes", () => {
  assert.match(message({ ...job, waitlisted: true }).text, /lista de espera/);
  const assignment = { ...job, kind: "assignment", committee: "A & B", representation: "<México>" };
  assert.match(message(assignment).subject, /confirmada/);
  assert.match(message({ ...assignment, correction: true }).subject, /Actualización/);
  assert.match(message(assignment).html, /A &amp; B/);
  for (const kind of ["approval", "resend"]) {
    const mail = message({ ...job, kind, codes: [{ name: "<img>", code: "CODIGO" }] });
    assert.match(mail.html, /&lt;img&gt;/);
    assert.match(mail.text, /<img>: CODIGO/);
    assert.ok(!mail.subject.includes("CODIGO"));
  }
});

test("timeouts, cuota, rechazos y respuestas ambiguas", async () => {
  for (const [status, expected] of [[429,"pending"],[503,"pending"],[422,"failed"],[409,"review"],[200,"review"]]) {
    const result = await sendReceipt(job, config, async () => new Response(null, { status }));
    assert.equal(result.state, expected);
  }
  assert.equal((await sendReceipt(job, config, async () => { throw Error(); })).state, "pending");
});

test("el acuse conserva el orden de las opciones y escapa datos del registro", () => {
  const mail = message({ ...job, participants: [{name: "A", school: "A & B"}, {name: "<B>"}],
    official: true, institution: "Colegio", preferences: [{committee: "ONU", options: ["Chile", "México"]}] });
  assert.match(mail.subject, /codelegación/);
  assert.match(mail.html, /A &amp; B/);
  assert.match(mail.html, /&lt;B&gt;/);
  assert.match(mail.html, /1. Chile<br>2. México/);
  assert.match(mail.text, /Delegación oficial: Colegio/);
  assert.match(mail.text, /https:\/\/wa.me\//);
});

test("el aviso interno omite códigos, contacto y enlaces sociales", () => {
  const mail = message({ ...job, kind: "finance", operation: "expansion", payment: "DEMO", people: 2,
    contactName: "PRIVADO", codes: [{name:"A", code:"SECRETO"}] });
  assert.match(mail.subject, /Ampliación/);
  assert.match(mail.text, /Solicitud de pago: DEMO/);
  assert.doesNotMatch(mail.html + mail.text, /PRIVADO|SECRETO|wa\.me|instagram/);
});

test("la cabecera PNG viaja en el mensaje y coincide con el CID del HTML", async () => {
  const result = await sendReceipt(job, config, async (_, options) => {
    const { attachments, html, text } = JSON.parse(options.body);
    assert.equal(attachments.length, 1);
    const [image] = attachments;
    assert.equal(image.content_type, "image/png");
    assert.ok(html.includes('src="cid:' + image.content_id + '"'));
    assert.match(html, /alt="SMMUN 2027 · Our Spark"/);
    assert.doesNotMatch(html, /<img[^>]+src="https?:/);
    assert.ok(text.includes(job.folio));
    const png = Buffer.from(image.content, "base64");
    assert.equal(png.subarray(0, 8).toString("hex"), "89504e470d0a1a0a");
    assert.equal(png.readUInt32BE(16), 1200);
    assert.equal(png.readUInt32BE(20), 308);
    return Response.json({ id: "demo" });
  });
  assert.equal(result.state, "accepted");
});
