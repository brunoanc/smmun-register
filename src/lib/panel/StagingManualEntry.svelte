<script lang="ts">
  import { enhance, type SubmitFunction } from "$app/forms";
  import { untrack } from "svelte";
  import { fields, levels } from "../../../supabase/functions/delegation-registration/validation.ts";
  import { money } from "./staging-presentation";
  import ManualReceipt from "./ManualReceipt.svelte";
  import { manualPreferences, type ManualPreference } from "./manual-submission";
  import type { ReceiptRequirements } from "./manual-receipt";

  type Status = {
    startsOn: string; amount: number | null; open: true; state: "open" | "waitlist"; paymentRequired: boolean;
    rulesVersion: string; paymentRevision: string; consentVersion: string;
    medicalConsent?: string | null; guardianConsent?: string | null;
    privacyUrl: string | null; rulesUrl: string | null;
    edition: string; clabe: string | null; instructions: string;
    requirements: ReceiptRequirements & {
      minAge: number; maxAge: number | null; maxCommitteePreferences: number; maxDelegationPreferences: number;
    };
    options: { id: string; committee: string; name: string }[];
  };
  let { settings, count: initialCount, requestId, operatorId, submit, busy }: {
    settings: unknown; count: number; requestId: string; operatorId?: string; submit: SubmitFunction; busy: boolean;
  } = $props();
  type Mode = { count: number; official: boolean; status: Status | { open: false; state: "closed" | "upcoming"; versionsReady?: false } | null };
  const modes = $derived(settings as Mode[]);
  const missingVersions = $derived(modes.some(({ status }) => status?.open === false && status.versionsReady === false));
  const versionsMessage = "Falta la versión del consentimiento o del reglamento. Pide a Administración que la configure en «Reglamento y privacidad» y actualiza los requisitos.";
  function firstOpen() {
    const preferred = modes.findIndex(mode => mode.count === initialCount && mode.status?.open);
    return preferred >= 0 ? preferred : modes.findIndex(mode => mode.status?.open);
  }
  let index = $state(untrack(firstOpen));
  const mode = $derived(modes[index]);
  const status = $derived(mode?.status);
  const count = $derived(mode?.count);
  const official = $derived(mode?.official);
  // Keep the rankings visible while the modality is closed or offline.
  let previous = $state.raw<Status>();
  const catalog = $derived(status?.open ? status : previous);
  const committees = $derived(catalog ? [...new Set(catalog.options.map(option => option.committee))] : []);
  const missingTariff = $derived(status?.open && status.paymentRequired && status.amount == null);
  let selected = $state<ManualPreference[]>([]);
  let confirmation: HTMLDialogElement;
  let pendingMode = $state<number | null>(null);

  $effect.pre(() => {
    if (index < 0) index = firstOpen();
    if (!status?.open) return;
    previous = status;
    const current = status;
    selected = untrack(() => manualPreferences(selected, committees, current.options, current.requirements));
  });

  function changeMode(select: HTMLSelectElement) {
    const next = Number(select.value);
    if (next === index) return;
    if (modes[next].count !== count && selected.some(choice => choice.committee)) {
      select.value = String(index);
      pendingMode = next;
      confirmation.showModal();
      return;
    }
    applyMode(next);
  }

  function applyMode(next: number) {
    if (modes[next].count !== count) selected = [];
    index = next;
  }
</script>

<div>
  {#if !mode}
    <p role="alert">{missingVersions ? versionsMessage : modes.some(item => !item.status)
      ? "No se pudieron cargar todas las modalidades. Reintenta la consulta."
      : "No hay modalidades disponibles. Actualiza los requisitos cuando abra el registro."}</p>
  {:else}
  <p>Verifica los datos del participante antes de guardar el alta.</p>
  <form method="POST" enctype="multipart/form-data" use:enhance={submit}
    data-review={"¿Registrar la solicitud de " + count + (count === 1 ? " persona" : " personas") + (status?.state === "open" ? "? La asignación quedará pendiente." : " en lista de espera?")}>
    <h3>1. Modalidad</h3>
    <label>Participantes y pertenencia
      <select value={String(index)} onchange={e => changeMode(e.currentTarget)}>
        {#each modes as item, i}
          <option value={String(i)} disabled={!item.status?.open}>
            {item.count === 1 ? "Individual" : "Codelegación"} · {item.official ? "Delegación oficial" : "Independiente"}
            {#if item.status?.state === "waitlist"} · Lista de espera
            {:else if item.status?.state === "closed"} · Cerrada
            {:else if item.status?.state === "upcoming"} · Próximamente
            {:else if !item.status} · Sin conexión{/if}
          </option>
        {/each}
      </select>
    </label>
    {#if !status}
      <p role="alert">No se pudieron consultar los requisitos de esta modalidad. Actualízalos antes de confirmar el alta.</p>
    {:else if !status.open}
      <p role="alert">{missingVersions ? versionsMessage : "La modalidad seleccionada no está disponible. Elige otra o actualiza los requisitos cuando vuelva a abrir."}</p>
    {:else if modes.some(item => !item.status)}
      <p role="status">No se pudieron consultar todas las modalidades.</p>
    {/if}
    <h3>2. Datos de participantes</h3>
    <div class="people">
      {#each [0,1] as i}
        <fieldset hidden={i >= count} disabled={i >= count || !status?.open}>
          <legend>Participante {i + 1}</legend>
          {#each Object.entries(fields) as [field, label]}
            <label>{label}
              {#if field === "level"}
                <select name={field + i} required>
                  <option value="">Elegir</option>
                  {#each levels as value}<option>{value}</option>{/each}
                </select>
              {:else}
                <input name={field + i} required maxlength="1000"
                  type={field === "birthDate" ? "date" : field === "email" ? "email" : field.toLowerCase().endsWith("phone") ? "tel" : "text"} />
                {#if field === "birthDate" && status?.open}
                  {@const { minAge, maxAge } = status.requirements}
                  <small>Al inicio del evento ({status.startsOn.split("-").reverse().join("/")}) debe tener
                    {maxAge == null ? minAge + " años o más" : "de " + minAge + " a " + maxAge + " años"}.</small>
                {/if}
              {/if}
            </label>
          {/each}
          <label>Otro nivel, si aplica <input name={"otherLevel" + i} maxlength="1000" /></label>
          <label>Necesidades específicas (opcional)<textarea name={"specificNeeds" + i} maxlength="1000"></textarea></label>
          <div hidden={!official}><label>Código oficial <input name={"code" + i} required disabled={!official} maxlength="128" /></label></div>
        </fieldset>
      {/each}
    </div>
    {#if status?.open}
    <input type="hidden" name="operation" value="manual" />
    <input type="hidden" name="requestId" value={requestId} />
    <input type="hidden" name="operatorId" value={operatorId} />
    <input type="hidden" name="count" value={count} />
    <input type="hidden" name="startsOn" value={status.startsOn} />
    <input type="hidden" name="edition" value={status.edition} />
    <input type="hidden" name="amount" value={status.amount ?? ""} />
    <input type="hidden" name="waitlisted" value={status.state === "waitlist"} />
    <input type="hidden" name="rulesVersion" value={status.rulesVersion} />
    <input type="hidden" name="paymentRevision" value={status.paymentRevision} />
    <input type="hidden" name="consentVersion" value={status.consentVersion} />
    {#if missingTariff}
      <p role="alert">Falta configurar la tarifa de esta modalidad. No solicites el pago hasta que se publique.</p>
    {:else if status.paymentRequired}
      <p>Importe · {money(status.amount)} MXN</p>
      <p>{status.instructions}</p>
      {#if status.clabe}<p>CLABE · {status.clabe}</p>{/if}
    {/if}
    {#key count + "/" + status.amount + "/" + status.paymentRevision}
      <ManualReceipt requirements={status.requirements} disabled={!status.paymentRequired || missingTariff} />
    {/key}
    {#if status.state === "waitlist"}<p>La solicitud entrará en lista de espera.</p>{/if}
    {/if}
    {#if catalog}
    <fieldset disabled={!status?.open}>
      <legend>3. Preferencias en orden</legend>
      {#each selected as choice, i}
        <label>Comité {i + 1}
          <select name="committee" bind:value={choice.committee} onchange={() => choice.ids = []} required>
            <option value="">Elegir comité</option>
            {#each committees as committee (committee)}
              <option value={committee} disabled={selected.some((item, index) => index !== i && item.committee === committee)}>{committee}</option>
            {/each}
          </select>
        </label>
        {#if choice.committee}
          {@const options = catalog.options.filter(option => option.committee === choice.committee)}
          {#key choice.committee}
            {@const isCourt = choice.committee === "Corte IDH"}
            {#each options.slice(0, isCourt ? 1 : catalog.requirements.maxDelegationPreferences) as _, rank (rank)}
              <label>{isCourt ? "Rol" : `Representación ${rank + 1}`}
                <select name={"option" + i} bind:value={choice.ids[rank]} required>
                  <option value="">{isCourt ? "Elegir rol" : "Elegir representación"}</option>
                  {#each options as option (option.id)}
                    <option value={option.id} disabled={choice.ids.some((id, index) => index !== rank && id === option.id)}>{option.name}</option>
                  {/each}
                </select>
              </label>
            {/each}
          {/key}
        {/if}
      {/each}
    </fieldset>
    {/if}
    {#if status?.open}
    <h3>4. Revisión y consentimiento</h3>
    {#if status.medicalConsent}<p>{status.medicalConsent}</p>{/if}
    {#if status.guardianConsent}<p>{status.guardianConsent}</p>{/if}
    {#if status.rulesUrl}<a href={status.rulesUrl} target="_blank" rel="noreferrer">Consultar reglamento ({status.rulesVersion}) ↗</a>{/if}
    {#if status.privacyUrl}
      <a href={status.privacyUrl} target="_blank" rel="noreferrer">Consultar aviso de privacidad ↗</a>
      {#key status}
        <label><input type="checkbox" name="consent" required /> Se confirmaron los datos y se aceptaron el reglamento y el protocolo del SMMUN.</label>
      {/key}
    {:else}
      <p role="alert">No se pudo obtener el aviso de privacidad. Actualiza los requisitos antes de confirmar el alta.</p>
    {/if}
    {/if}
    <button class="spark-button--primary" disabled={busy || !status?.open || !status.privacyUrl || missingTariff}>Guardar registro manual</button>
  </form>
  {/if}
  <dialog bind:this={confirmation} aria-labelledby="mode-title" aria-describedby="mode-description"
    onclose={() => pendingMode = null}>
    <h3 id="mode-title">¿Cambiar a {pendingMode !== null && modes[pendingMode].count === 2 ? "Codelegación" : "Individual"}?</h3>
    <p id="mode-description">Se reiniciarán las preferencias. Se conservarán los datos de los participantes.</p>
    <div class="mode-actions">
      <button type="button" class="spark-button--secondary" onclick={() => confirmation.close()}>Cancelar</button>
      <button type="button" class="spark-button--primary" onclick={() => {
        if (pendingMode !== null) applyMode(pendingMode);
        confirmation.close();
      }}>Aceptar</button>
    </div>
  </dialog>
</div>

<style>
  .mode-actions { display: flex; justify-content: flex-end; flex-wrap: wrap; gap: .75rem; }
  fieldset, form { margin-block: 1rem; }
  .people { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 16rem), 1fr)); gap: 1rem; }
  label { display: block; margin-block: .5rem; }
  input:not([type="checkbox"]), select { display: block; max-width: 100%; }
</style>
