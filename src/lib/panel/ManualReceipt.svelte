<script lang="ts">
  import { manualReceipt, type ReceiptRequirements } from "./manual-receipt";

  let { requirements, disabled = false }: { requirements: ReceiptRequirements; disabled?: boolean } = $props();
  const receipt = $derived(manualReceipt(requirements));

  let input: HTMLInputElement;

  function validate() {
    input.setCustomValidity(receipt.validate(input.files?.[0]));
  }

  $effect(validate);
</script>

<div hidden={disabled}>
  <label>Comprobante de pago · {receipt.label}
    <input bind:this={input} name="receipt" type="file" required {disabled} accept={receipt.accept} onchange={() => {
      validate();
      input.reportValidity();
    }} />
  </label>
</div>
