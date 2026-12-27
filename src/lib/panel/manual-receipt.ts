import { receiptExtension } from "../../../supabase/functions/_shared/validation.ts";

const manualReceiptMaxMb = 4;
export const manualReceiptMaxBytes = manualReceiptMaxMb * 1_000_000;
export const manualReceiptSizeError = `El comprobante debe pesar ${manualReceiptMaxMb} MB o menos.`;

export type ReceiptRequirements = { maxReceiptBytes: number; receiptExtensions: string[] };

export function manualReceipt({ maxReceiptBytes, receiptExtensions }: ReceiptRequirements) {
  const limit = Math.min(manualReceiptMaxBytes, maxReceiptBytes);
  const size = limit % 1_000_000 === 0 ? limit / 1_000_000 + " MB" : limit.toLocaleString("es-MX") + " bytes";
  const formats = receiptExtensions.join(", ").toUpperCase();
  return {
    accept: receiptExtensions.map(extension => "." + extension).join(","),
    label: formats + " · máximo " + size,
    validate(file?: File) {
      if (!file) return "";
      if (file.size > limit) return `El comprobante debe pesar ${size} o menos.`;
      const extension = receiptExtension(file);
      return extension && receiptExtensions.includes(extension) ? "" : "Formatos permitidos: " + formats + ".";
    },
  };
}
