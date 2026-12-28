-- El CSV espera a que termine la lectura de Sheets antes de bloquear el catálogo.
-- La sesión de catalog-sync ya tiene el primer bloqueo y puede volver a tomarlo.
do $migration$
declare
    importer text := pg_get_functiondef('catalog.import_representations(text,jsonb,boolean,boolean)'::regprocedure);
    write_lock constant text := $sql$perform pg_advisory_xact_lock(hashtextextended('catalog.representations:' || target_edition, 0));$sql$;
begin
    if strpos(importer, write_lock) = 0 then
        raise exception 'Cambió el bloqueo del importador de representaciones';
    end if;
    execute replace(importer, write_lock,
        $sql$perform pg_advisory_xact_lock(hashtextextended('catalog.sync:' || target_edition, 0));
        $sql$ || write_lock);
end $migration$;
