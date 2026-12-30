<script lang="ts">
  import { enhance, type SubmitFunction } from "$app/forms";
  import ManualReceipt from "./ManualReceipt.svelte";
  import { money, type Config } from "./staging-presentation";

  let { settings, submit, busy, requestId, operatorId }: {
    settings: Config["faculty"] | null; submit: SubmitFunction; busy: boolean; requestId: string; operatorId?: string;
  } = $props();
  let count = $state(1);
  const total = $derived(settings?.consentReady && settings.unit_amount && settings.privacy_url ? settings.unit_amount * count : null);
</script>

{#if settings && !settings.consentReady}
  <p role="alert">Falta la versión del consentimiento de Faculty. Pide a Administración que la configure en «Reglamento de Delegaciones» y actualiza los requisitos.</p>
{:else if !total}
  <p role="alert">No se pudo obtener la tarifa o el aviso de privacidad de Faculty. Actualiza los requisitos antes de confirmar el alta.</p>
{/if}
<form method="POST" enctype="multipart/form-data" use:enhance={submit}
  data-review={total && "¿Crear la delegación con " + count + (count === 1 ? " integrante" : " integrantes") +
    " y dejar " + money(total) + " MXN en revisión?"}>
  <input type="hidden" name="operation" value="manual_faculty" />
  <input type="hidden" name="requestId" value={requestId} />
  <input type="hidden" name="operatorId" value={operatorId} />
  <h3>Institución y responsable</h3>
  <label>Institución<input name="institution" required maxlength="254" /></label>
  <div class="form-grid">
    <label>Nombre(s)<input name="firstName" required maxlength="254" /></label>
    <label>Apellidos<input name="lastName" required maxlength="254" /></label>
    <label>Correo electrónico<input type="email" name="email" required maxlength="254" /></label>
    <label>Teléfono<input type="tel" name="phone" required maxlength="254" /></label>
  </div>
  <label>Cargo<input name="position" required maxlength="254" /></label>
  <h3>Integrantes y pago</h3>
  {#each Array(count) as _, i}
    <div class="form-grid">
      <label>Nombre(s) {i + 1}<input name="memberFirstName" required maxlength="254" /></label>
      <label>Apellido(s) {i + 1}<input name="memberLastName" required maxlength="254" /></label>
    </div>
  {/each}
  <button type="button" onclick={() => count++}>Agregar integrante</button>
  <button type="button" disabled={count === 1} onclick={() => count--}>Quitar último integrante</button>

  {#if total && settings}
    <input type="hidden" name="unitAmount" value={settings.unit_amount} />
    <input type="hidden" name="paymentRevision" value={settings.paymentRevision} />
    <div class="line" aria-live="polite">
      <span>{count} × {money(settings.unit_amount)}</span>
      <strong>{money(total)} MXN</strong>
    </div>
    {#if settings.instructions}<p>{settings.instructions}</p>{/if}
    {#if settings.clabe}<p>CLABE · {settings.clabe}</p>{/if}
    {#key total + "/" + settings.paymentRevision}
      <ManualReceipt requirements={settings.requirements} />
    {/key}
    <a href={settings.privacy_url} target="_blank" rel="noreferrer">Consultar aviso de privacidad ↗</a>
    {#if settings.rules_url}<a href={settings.rules_url} target="_blank" rel="noreferrer">Consultar reglamento de Faculty ↗</a>{/if}
    {#key settings}
      <label class="check"><input type="checkbox" name="consent" required /> Se confirmaron los datos y se aceptó el protocolo del SMMUN{settings.rules_url ? " y el reglamento de Faculty" : ""}.</label>
    {/key}
    <p class="subheading">Finanzas revisará el pago antes de emitir los códigos de inscripción.</p>
  {/if}
  <button class="primary" disabled={busy || !total}>Crear delegación oficial</button>
</form>
