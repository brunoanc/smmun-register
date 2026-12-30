# Registro público de faculty

El sitio institucional publica `/registro/faculty/`. Por defecto, el alta requiere cuatro integrantes o más y entrega un folio externo aleatorio. Una ampliación añade al menos un integrante a la misma DO y aplica la tarifa vigente al enviarla. Cada operación conserva sus integrantes previstos, comprobante privado, tarifa en centavos MXN, importe y aceptación general. La recepción deja el pago En revisión. Finanzas acredita pagos y emite códigos en el ensayo de staging, donde los acuses automáticos están desactivados.

## Configuración de desarrollo y staging

1. Aplica la migración en un destino aislado y crea un login PostgreSQL miembro de `faculty_intake`. Usa TLS en staging. Configura `FACULTY_DATABASE_URL`, `FACULTY_EDITION` y `FACULTY_ORIGIN` en la Edge Function `faculty-registration`. En `FACULTY_ORIGIN` indica uno o varios orígenes exactos del frontend separados por comas, sin ruta ni barra final.
2. Configura `faculty.editions` con la misma edición, tarifa por persona en centavos, instrucciones de pago, URL del aviso y mínimos de alta y ampliación. La edición empieza cerrada y solo puede abrirse con instrucciones de pago que contengan texto. Para aceptar solicitudes, la misma edición debe tener una versión de consentimiento no vacía en `delegation.editions`. La recepción de delegaciones puede permanecer cerrada. Usa datos sintéticos en staging.
3. Antes de ejecutar o compilar el sitio público, exporta `VITE_FACULTY_API_URL` apuntando a `/functions/v1/faculty-registration` en el mismo entorno. La compilación añade su origen a la política CSP.
4. Despliega la versión actualizada de `delegation-receipts` después de migrar la base. Reutiliza su programación Cron y credenciales de Resend. El correo se dirige al contacto original y se deduplica por operación. Comprueba los reintentos agotados en `mail.jobs` antes de reenviar por correo. [Configuración del trabajador](delegation-registration.md#desarrollo-y-staging)

## Contrato de recepción

Usa una URL HTTP o HTTPS para el aviso de privacidad o una ruta del sitio público que empiece con una sola barra, como `/privacidad/`. Antes de migrar, corrige las direcciones con barras invertidas o espacios sin codificar. Usa `%20` para representar un espacio en la ruta.

- `GET /status` informa la disponibilidad, el identificador público `edition`, el nombre visible `displayName`, `unitAmount`, `paymentRevision`, las instrucciones de pago, `privacyUrl` y los requisitos. Configura `min_roster_size` y `min_expansion_size` entre 1 y 1000. El alta manual del panel admite una persona. Revisa la [configuración compartida](delegation-registration.md#configuración-de-la-edición).
- `GET /fees` publica las tarifas en centavos y `minRosterSize` incluso antes de la apertura. Los importes sin publicar se devuelven como `null`. La cuota de codelegación es el total de la pareja.
- `POST /submit` recibe multipart con `payload`, `receipt` obligatorio y la cabecera `Idempotency-Key` con un UUID. El JSON incluye `kind` (`initial` o `expansion`), `edition`, `unitAmount`, `paymentRevision`, `consent: true` y `roster`. Cada integrante tiene `firstName` y `lastName`. El alta envía `contact` con `firstName`, `lastName`, `email`, `phone`, `institution` y `position`. La ampliación envía `folio`.
- Cada operación devuelve el folio de la institución y su propia fecha `receivedOn` en Mérida. En Faculty, `paymentRevision` también cambia al modificar el enlace del aviso de privacidad o la versión compartida del consentimiento. Cada solicitud guarda la versión aceptada en `faculty.requests.consent_version`. Un cambio de aviso, tarifa, condiciones o edición devuelve `review_changed` con el estado actualizado. La [consulta de envíos](delegation-registration.md#envíos-y-recuperación) devuelve el acuse sin `waitlisted`.
- El alta manual obtiene `paymentRevision` de la configuración del panel y muestra las instrucciones y la CLABE disponibles incluso con la recepción pública cerrada. Si cambia el aviso, el total, la cuenta, las instrucciones o los requisitos del archivo, el panel conserva la lista y pide que revises las condiciones, confirmes el consentimiento y vuelvas a adjuntar el comprobante.

## Migración de nombres

Los registros nuevos guardan los nombres separados en `faculty.requests.roster_members` y conservan el nombre completo en `roster` para el panel. Antes de habilitar la recepción, pausa la emisión de códigos y revisa los códigos vigentes y pagos pendientes de grupos activos de la edición con [registration-names.sql](../supabase/operations/registration-names.sql).

Desde un directorio privado fuera del repositorio, configura la conexión de psql al destino correspondiente y usa la ruta absoluta del script. Sustituye `staging-2027` por la edición interna del destino.

```sh
umask 077
psql -X -v edition=staging-2027 -f "$SCRIPT"
# Completa review, first_name y last_name en registration-names.csv según la tabla.
psql -X -v edition=staging-2027 -v apply=1 -f "$SCRIPT"
```

Importa el CSV como texto UTF-8 y conserva todas las filas. No cambies `source_id`, `member` ni `full_name`. El prefijo `Nombre · ` protege la celda al abrirla en una hoja de cálculo. Déjalo en esa columna y no lo copies en los campos de nombres. Usa formato de texto también para los campos que completes. Si tienes un CSV del formato anterior, vuelve a exportarlo en otro directorio privado.

| Valor de `review` | Qué hacer |
| --- | --- |
| `verified` | Separa el nombre en `first_name` y `last_name`. El nombre reconstruido debe coincidir con el original salvo espacios. |
| `corrected` | Si falta un apellido u otro dato, confirma el nombre completo con la institución antes de llenar ambos campos. Esta opción también sustituye el nombre mostrado en el código o la lista del pago. |
| `deferred` | Si no puedes verificar el nombre, deja ambos campos vacíos. No inventes apellidos. |

Cada código emitido (`member` igual a cero) se procesa por separado. Para los pagos pendientes, `member` es la posición en la lista. Si se aplaza un integrante, el pago completo queda sin migrar y no se puede aprobar. Los demás pagos y códigos verificados sí se procesan. Vuelve a exportar para revisar los pendientes, incluidos todos los integrantes de los pagos aplazados. La importación rechaza filas duplicadas, faltantes o desactualizadas. No se exportan los códigos. Elimina los CSV al terminar.

Finanzas muestra **Nombre pendiente** en los códigos vigentes sin nombres verificados. Quedan fuera de la copia, el reenvío y el registro hasta que se verifique el nombre. La migración conserva el código original.

Los correos de aprobación esperan a que se verifiquen los nombres de todos los códigos vigentes sin usar de ese pago. Los reenvíos que ya estaban en cola al migrar esperan la verificación de esos códigos en toda la delegación, incluidas las ampliaciones. La espera conserva el envío original y no consume intentos. Mientras tanto, Finanzas muestra el motivo y bloquea nuevos reenvíos de esa delegación. Los demás pagos pueden seguir enviándose.

Los reenvíos solicitados después de migrar incluyen solo los códigos disponibles con nombres verificados. Los nombres aplazados no retrasan estos nuevos envíos.

Antes de migrar, deja terminar los envíos en curso. Si ya hubo envíos parciales o trabajos marcados como `obsolete`, contrasta el historial de entrega con los pagos vigentes y los destinatarios antes de reenviar. La migración no reactiva trabajos obsoletos.
