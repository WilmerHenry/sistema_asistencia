-- ================================================================
-- Migración: Agregar fk_trabajador a asistencia
-- y actualizar trigger para calcular orden por sede + trabajador + día
-- ================================================================

-- 1. Agregar columna fk_trabajador a la tabla asistencia
ALTER TABLE public.asistencia
    ADD COLUMN IF NOT EXISTS fk_trabajador uuid;

-- 2. Reemplazar la función del trigger
CREATE OR REPLACE FUNCTION public.asistencia_set_orden() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
declare
  v_zona_horaria text;
  v_dia date;
  v_next smallint;
begin

  -- Obtener zona horaria de la sede
  select s.zona_horaria
  into v_zona_horaria
  from public.sedes s
  where s.id_sede = new.fk_sede;

  -- Si no mandan fecha_hora usar hora local de la sede
  if new.fecha_hora is null then
    new.fecha_hora := timezone(coalesce(v_zona_horaria,'America/Lima'), now());
  end if;

  -- Si orden ya viene definido no modificar
  if new.orden is not null then
    return new;
  end if;

  v_dia := new.fecha_hora::date;

  -- Evitar conflictos concurrentes (ahora por trabajador+sede+día)
  perform pg_advisory_xact_lock(
    hashtextextended(new.fk_trabajador::text || new.fk_sede::text || v_dia::text, 0)
  );

  -- Calcular siguiente orden del día por trabajador y sede
  select coalesce(max(a.orden),0) + 1
  into v_next
  from public.asistencia a
  where a.fk_trabajador = new.fk_trabajador
    and a.fk_sede = new.fk_sede
    and a.fecha_hora::date = v_dia;

  new.orden := v_next;

  return new;

end;
$$;

-- 3. Asegurar que el trigger existe (si no fue creado previamente)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgname = 'trg_asistencia_set_orden'
      AND tgrelid = 'public.asistencia'::regclass
  ) THEN
    CREATE TRIGGER trg_asistencia_set_orden
      BEFORE INSERT ON public.asistencia
      FOR EACH ROW
      EXECUTE FUNCTION public.asistencia_set_orden();
  END IF;
END
$$;
