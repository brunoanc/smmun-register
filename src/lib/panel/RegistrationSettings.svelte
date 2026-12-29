<script lang="ts">
  import { enhance, type SubmitFunction } from "$app/forms";
  import { periodLabels, periodState, type Config } from "./staging-presentation";

  let { config, operatorId, setting, editable, busy, submit }: {
    config: Config; operatorId?: string; setting: string; editable: boolean; busy: boolean; submit: SubmitFunction;
  } = $props();

  const d = $derived(config.delegations);
  const f = $derived(config.faculty);
  const opensFaculty = $derived(setting === "documents" && f.is_open && !f.consentReady);
  const modalities = {
    independent1: "Individual independiente", independent2: "Codelegación independiente",
    official1: "Individual de delegación oficial", official2: "Codelegación de delegación oficial",
  };
</script>

<form method="POST" use:enhance={submit} data-review={opensFaculty
  ? "¿Guardar los cambios y abrir la recepción pública de Faculty ahora?"
  : "¿Guardar estos cambios para la edición actual?"}>
  <input type="hidden" name="operation" value="save_settings" />
  <input type="hidden" name="operatorId" value={operatorId} />
  <input type="hidden" name="setting" value={setting} />
  <input type="hidden" name="expected" value={config.revision} />
  <fieldset disabled={!editable || busy}>
    {#if setting === "edition"}
      <label>Nombre de la edición en el panel y la API<input name="public_name" value={config.public_name} maxlength="254" required /></label>
      <p>Los formularios públicos y los acuses conservan el nombre configurado en el sitio web.</p>
      <label>Inicio del modelo<input type="date" name="starts_on" value={d.starts_on} required /></label>
      <p>La fecha de inicio determina la edad de los participantes.</p>
    {:else if setting === "faculty" || setting === "delegation"}
      {@const missingVersions = !f.consentReady}
      <label>Recepción pública
        <select name="state" value={periodState(setting === "faculty" ? f : d)}>
          {#each Object.entries(periodLabels) as [key, label] (key)}
            <option value={key} disabled={missingVersions && key === "open"}>{label}</option>
          {/each}
        </select>
      </label>
      {#if setting === "faculty" && !f.consentReady}
        <p role="alert">Configura la versión del consentimiento en «Reglamento de Delegaciones» para habilitar las altas de Faculty.
          {#if f.is_open}La recepción pública se abrirá al configurarla, salvo que guardes otro estado antes.{/if}
        </p>
      {:else if missingVersions}
        <p role="alert">Configura la versión del consentimiento en «Reglamento de Delegaciones» para habilitar las altas públicas y manuales.</p>
      {:else}
        <p>Próximamente mantiene la recepción cerrada hasta que la abras. Las altas manuales siguen disponibles.</p>
      {/if}
    {:else if setting === "modalities"}
      <p>Las restricciones también se aplican a las altas manuales. Elige «Según el cupo» para quitar una restricción.</p>
      {#each Object.entries(modalities) as [key, label] (key)}
        <label>{label}
          <select name={key} value={config.modalities?.[key] ?? "auto"}>
            <option value="auto">Según el cupo</option>
            <option value="waitlist">Lista de espera</option>
            <option value="upcoming">Próximamente</option>
            <option value="closed">Cerrada</option>
          </select>
        </label>
      {/each}
    {:else if setting === "payment"}
      <label>CLABE para ambos registros (opcional)
        <input name="clabe" inputmode="numeric" pattern={"[0-9]{18}"} maxlength="18" placeholder="18 dígitos" value={f.clabe ?? ""} />
      </label>
      <label>Correo de Finanzas<input name="finance_email" type="email" value={d.finance_email ?? ""} required /></label>
      <label>Instrucciones de pago independiente
        <textarea name="payment_instructions" rows="4" value={d.payment_instructions} required></textarea>
      </label>
      <label>Instrucciones de pago de Faculty
        <textarea name="instructions" rows="4" value={f.instructions ?? ""} required={f.is_open}></textarea>
      </label>
    {:else if setting === "ages"}
      <div class="form-grid">
        <label>Edad mínima<input name="min_age" type="number" min="1" value={d.min_age} required /></label>
        <label>Edad máxima<input name="max_age" type="number" min="1" value={d.max_age} placeholder="Sin límite" /></label>
      </div>
      <p>Deja la edad máxima en blanco si no hay límite.</p>
    {:else if setting === "preferences"}
      <label>Máximo de comités<input name="max_committee_preferences" type="number" min="1" value={d.max_committee_preferences} required /></label>
      <label>Máximo de representaciones por comité
        <input name="max_delegation_preferences" type="number" min="1" value={d.max_delegation_preferences} required />
      </label>
      <p>En Corte IDH, cada participante elige un solo rol, independientemente de este límite.</p>
    {:else if setting === "roster"}
      <label>Registro inicial<input name="min_roster_size" type="number" min="1" max="1000" value={f.min_roster_size} required /></label>
      <label>Ampliación<input name="min_expansion_size" type="number" min="1" max="1000" value={f.min_expansion_size} required /></label>
      <p>Las altas manuales de delegaciones oficiales admiten desde un integrante.</p>
    {:else if setting === "receipts"}
      <label>Tamaño máximo en MB
        <input name="receipt_mb" type="number" min="0.000016" max="10" step="0.000001"
          value={f.requirements.maxReceiptBytes / 1_000_000} required />
      </label>
      <p>El registro público admite hasta 10 MB. En las altas manuales el límite es de 4 MB o el valor indicado si es menor.</p>
      <fieldset>
        <legend>Formatos permitidos</legend>
        <div class="formats">
          {#each ["pdf", "jpg", "jpeg", "png", "webp"] as ext (ext)}
            <label class="check"><input name="receipt_extensions" type="checkbox" value={ext}
              checked={f.requirements.receiptExtensions.includes(ext)} /> {ext.toUpperCase()}</label>
          {/each}
        </div>
      </fieldset>
    {:else if setting === "documents" || setting === "faculty_documents"}
      {@const faculty = setting === "faculty_documents"}
      {@const docs = faculty ? f : d}
      {@const rulesLink = faculty ? config.links.faculty_rules_url : config.links.rules_url}
      {@const noticeLink = faculty ? config.links.faculty_privacy_url : config.links.privacy_url}
      <p>Si aún no hay reglamento, deja ambos campos vacíos. Al publicar o reemplazar el documento, usa un enlace HTTPS y una versión nueva.</p>
      <label>Enlace del reglamento (opcional)<input name="rules_url" type="url" value={docs.rules_url ?? ""} /></label>
      {#if rulesLink}<a href={rulesLink} target="_blank" rel="noreferrer">Abrir reglamento actual ↗</a>{/if}
      <label>Versión del reglamento<input name="rules_version" value={docs.rules_url ? docs.rules_version ?? "" : ""} maxlength="1000" /></label>
      <label>Aviso de privacidad (opcional)<input type="url" name="privacy_url" value={docs.privacy_url === "/privacidad/" ? "" : docs.privacy_url ?? ""} placeholder="Aviso del sitio" /></label>
      {#if noticeLink}<a href={noticeLink} target="_blank" rel="noreferrer">Abrir aviso actual ↗</a>{/if}
      <label>Versión del aviso<input name="privacy_version" maxlength="1000" value={docs.privacy_version ?? ""} /></label>
      <p>Sin enlace se usa el aviso del sitio. Si el contenido cambia en la misma URL, actualiza la versión del aviso. Solo {faculty ? "Faculty" : "Delegaciones"} deberá confirmar de nuevo.</p>
      {#if !faculty}
        {#if opensFaculty}
          <p role="alert">Al guardar la versión del consentimiento se abrirá Faculty. Para mantenerla cerrada, cambia primero la recepción a «Cerrado».</p>
        {/if}
        <label>Versión del consentimiento general<input name="consent_version" value={d.consent_version} maxlength="1000" required={d.is_open || f.is_open} /></label>
        <p>Esta versión es compartida. Cámbiala solo si ambos formularios deben pedir una nueva confirmación.</p>
      {/if}
    {/if}
  </fieldset>
  {#if editable}<button class="primary" disabled={busy}>Guardar cambios</button>{/if}
</form>

<style>
  form > fieldset { min-width: 0; padding: 0; border: none; }
  .formats { display: flex; flex-wrap: wrap; gap: 0 18px; }
</style>
