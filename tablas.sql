--
-- PostgreSQL database dump
--

\restrict 6UGXgEAnQowCqu0By9fzda09LC4Gox9T52vqOpX2BrwTOg20HnkQMPUi4y5vHP5

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.9 (Ubuntu 17.9-1.pgdg24.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: DocsEmpresaPeruRUC_apisperu(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsEmpresaPeruRUC_apisperu"(p_ruc text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $_$
declare
  v_ruc text := trim(coalesce(p_ruc,''));
  v_key text;
  v_url text;

  r record;
  j jsonb;

  v_ok boolean := false;

  v_id_pais_pe uuid;
  v_id_tipo_ruc uuid;
  v_id_empresa uuid;

  v_ubigeo_int int;
  v_id_ubigeo uuid;

  v_razon_social text;
  v_nombre_comercial text;
  v_estado text;
  v_condicion text;
  v_direccion text;

  v_ubigeo_txt text;

  -- ✅ extras limpios (solo lo que NO está en columnas)
  v_extras jsonb := '{}'::jsonb;

  -- extras potenciales APISPERU
  v_capital text;
  v_tipo text;
begin
  if v_ruc = '' then
    raise exception 'ruc requerido';
  end if;

  if v_ruc !~ '^[0-9]{11}$' then
    return jsonb_build_object('ok', false, 'error', 'ruc_formato_invalido', 'ruc', v_ruc);
  end if;

  select decrypted_secret
    into v_key
  from vault.decrypted_secrets
  where name = 'apisperu'
  order by created_at desc
  limit 1;

  if v_key is null then
    raise exception 'Secret Vault no encontrado: apisperu';
  end if;

  select id_pais
    into v_id_pais_pe
  from public.paises
  where iso2 = 'PE';

  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  select d.id_doc_empresa
    into v_id_tipo_ruc
  from public.documento_empresa_formato d
  where d.codigo = 'RUC'
    and d.fk_pais = v_id_pais_pe
    and d.activo = true
  limit 1;

  if v_id_tipo_ruc is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento RUC no encontrado para PE');
  end if;

  v_url := format('https://dniruc.apisperu.com/api/v1/ruc/%s?token=%s', v_ruc, v_key);

  select *
    into r
  from extensions.http(('GET', v_url, null, null, null)::extensions.http_request);

  if r.status <> 200 then
    return jsonb_build_object('ok', false, 'status', r.status, 'error', 'http_error', 'body', coalesce(r.content,''));
  end if;

  j := (r.content)::jsonb;

  -- Parse APISPERU -> columnas principales
  v_razon_social := btrim(coalesce(j->>'razonSocial',''));
  v_nombre_comercial := nullif(btrim(coalesce(j->>'nombreComercial','')), '');
  v_estado := nullif(btrim(coalesce(j->>'estado','')), '');
  v_condicion := nullif(btrim(coalesce(j->>'condicion','')), '');
  v_direccion := nullif(btrim(coalesce(j->>'direccion','')), '');

  -- criterio de OK
  v_ok := (v_razon_social <> '' and v_estado is not null);

  -- ubigeo (de distrito)
  v_ubigeo_txt := nullif(btrim(coalesce(j->>'ubigeo','')), '');
  v_ubigeo_int := null;
  if v_ubigeo_txt is not null and v_ubigeo_txt ~ '^[0-9]+$' then
    v_ubigeo_int := v_ubigeo_txt::int;
  end if;

  if v_ubigeo_int is not null then
    select u.id_ubigeo
      into v_id_ubigeo
    from public.ubigeo u
    where u.fk_pais = v_id_pais_pe
      and u.codigo = v_ubigeo_int
    limit 1;
  end if;

  -- buscar empresa existente
  select e.id_empresa
    into v_id_empresa
  from public.empresas e
  where e.fk_pais = v_id_pais_pe
    and e.fk_tipo_doc = v_id_tipo_ruc
    and e.numero_documento = v_ruc
  limit 1;

  if not v_ok and v_id_empresa is null then
    -- devuelve raw completo SOLO en error (para diagnóstico)
    return jsonb_build_object('ok', false, 'error', 'ruc_no_encontrado', 'ruc', v_ruc, 'raw', j);
  end if;

  -- ✅ extras: solo campos NO modelados
  v_capital := nullif(btrim(coalesce(j->>'capital','')), '');
  v_tipo := nullif(btrim(coalesce(j->>'tipo','')), '');

  v_extras := jsonb_strip_nulls(jsonb_build_object(
    'capital', v_capital,
    'tipo', v_tipo
  ));

  if v_id_empresa is null then
    insert into public.empresas (
      fk_pais, fk_tipo_doc, numero_documento,
      razon_social, nombre_comercial,
      estado, condicion, fk_ubigeo, direccion,
      columnas_extras,
      activo
    )
    values (
      v_id_pais_pe, v_id_tipo_ruc, v_ruc,
      v_razon_social, v_nombre_comercial,
      v_estado, v_condicion, v_id_ubigeo, v_direccion,
      nullif(v_extras, '{}'::jsonb),
      true
    )
    returning id_empresa into v_id_empresa;

  else
    update public.empresas set
      razon_social = case when v_razon_social <> '' then v_razon_social else razon_social end,
      nombre_comercial = coalesce(v_nombre_comercial, nombre_comercial),
      estado = coalesce(v_estado, estado),
      condicion = coalesce(v_condicion, condicion),
      fk_ubigeo = coalesce(v_id_ubigeo, fk_ubigeo),
      direccion = coalesce(v_direccion, direccion),
      columnas_extras = case
        when v_extras = '{}'::jsonb then columnas_extras
        when columnas_extras is null then v_extras
        else columnas_extras || v_extras
      end,
      activo = true
    where id_empresa = v_id_empresa;
  end if;

  insert into public.verificacion_empresas (fk_empresa, verificado, fuente_verificacion, fecha_verificacion)
  values (v_id_empresa, v_ok, 'APISPERU', now());

  -- ✅ respuesta sin "raw" (si quieres, lo puedes dejar)
  return jsonb_build_object(
    'ok', v_ok,
    'id_empresa', v_id_empresa,
    'ruc', v_ruc
  );
end;
$_$;


--
-- Name: DocsEmpresaPeruRUC_consultor(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsEmpresaPeruRUC_consultor"(p_ruc text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $_$
declare
  v_ruc text := trim(coalesce(p_ruc,''));
  v_id_pais_pe uuid;
  v_id_tipo_ruc uuid;

  v_id_empresa uuid;
  v_ult_ok timestamptz;

  r_refresh jsonb := null;

  v_refresh_ok boolean := false;

  e_row jsonb;
begin
  if v_ruc = '' then
    raise exception 'ruc requerido';
  end if;

  if v_ruc !~ '^[0-9]{11}$' then
    return jsonb_build_object('ok', false, 'error', 'ruc_formato_invalido', 'ruc', v_ruc);
  end if;

  select id_pais into v_id_pais_pe
  from public.paises
  where iso2 = 'PE';

  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  select d.id_doc_empresa
    into v_id_tipo_ruc
  from public.documento_empresa_formato d
  where d.codigo = 'RUC'
    and d.fk_pais = v_id_pais_pe
    and d.activo = true
  limit 1;

  if v_id_tipo_ruc is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento RUC no encontrado para PE');
  end if;

  -- 1) Cache
  select e.id_empresa
    into v_id_empresa
  from public.empresas e
  where e.fk_pais = v_id_pais_pe
    and e.fk_tipo_doc = v_id_tipo_ruc
    and e.numero_documento = v_ruc
    and e.activo = true
  limit 1;

  -- si no existe, refrescar
  if v_id_empresa is null then
    r_refresh := public."DocsEmpresaPeruRUC_router"(v_ruc);
    v_refresh_ok := coalesce((r_refresh->>'ok'),'false') in ('true','t','1','yes','y');

    if not v_refresh_ok then
      return jsonb_build_object(
        'ok', false,
        'modo', 'refresh',
        'ruc', v_ruc,
        'error', 'router_fallo',
        'router', r_refresh
      );
    end if;

    select e.id_empresa
      into v_id_empresa
    from public.empresas e
    where e.fk_pais = v_id_pais_pe
      and e.fk_tipo_doc = v_id_tipo_ruc
      and e.numero_documento = v_ruc
      and e.activo = true
    limit 1;

    if v_id_empresa is null then
      return jsonb_build_object(
        'ok', false,
        'modo', 'refresh',
        'ruc', v_ruc,
        'error', 'router_ok_pero_no_registro_en_bd',
        'router', r_refresh
      );
    end if;
  end if;

  -- 2) última verificación ok
  select max(v.fecha_verificacion)
    into v_ult_ok
  from public.verificacion_empresas v
  where v.fk_empresa = v_id_empresa
    and v.verificado = true;

  -- 3) refrescar si viejo (6 meses)
  if v_ult_ok is null or v_ult_ok < (now() - interval '6 months') then
    r_refresh := public."DocsEmpresaPeruRUC_router"(v_ruc);
    v_refresh_ok := coalesce((r_refresh->>'ok'),'false') in ('true','t','1','yes','y');

    if v_refresh_ok then
      select max(v.fecha_verificacion)
        into v_ult_ok
      from public.verificacion_empresas v
      where v.fk_empresa = v_id_empresa
        and v.verificado = true;
    end if;
  end if;

  -- 4) devolver la vista (formato de app)
  select to_jsonb(v)
    into e_row
  from public.v_empresas v
  where v.id_empresa = v_id_empresa;

  if e_row is null then
    return jsonb_build_object(
      'ok', false,
      'error', 'no_encontrado_en_vista',
      'id_empresa', v_id_empresa
    );
  end if;

  return jsonb_build_object(
    'ok', true,
    'modo', 'cache',
    'ruc', v_ruc,
    'ultima_verificacion_ok', v_ult_ok,
    'empresa', e_row,
    'refresh', r_refresh
  );
end;
$_$;


--
-- Name: DocsEmpresaPeruRUC_peruapi(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsEmpresaPeruRUC_peruapi"(p_ruc text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $_$
declare
  v_ruc text := trim(coalesce(p_ruc,''));
  v_key text;
  v_url text;
  r record;
  j jsonb;

  v_ok boolean := false;

  v_id_pais_pe uuid;
  v_id_tipo_ruc uuid;
  v_id_empresa uuid;

  v_ubigeo_int int;
  v_id_ubigeo uuid;

  v_razon_social text;
  v_estado text;
  v_condicion text;
  v_direccion text;

  v_departamento text;
  v_provincia text;
  v_distrito text;
  v_fecha_actualizacion text;

  v_ubigeo_txt text;
begin
  if v_ruc = '' then
    raise exception 'ruc requerido';
  end if;

  if v_ruc !~ '^[0-9]{11}$' then
    return jsonb_build_object('ok', false, 'error', 'ruc_formato_invalido', 'ruc', v_ruc);
  end if;

  select decrypted_secret
    into v_key
  from vault.decrypted_secrets
  where name = 'peruapi'
  order by created_at desc
  limit 1;

  if v_key is null then
    raise exception 'Secret Vault no encontrado: peruapi';
  end if;

  select id_pais
    into v_id_pais_pe
  from public.paises
  where iso2 = 'PE';

  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  -- ✅ CORREGIDO: documento_empresa_formato
  select d.id_doc_empresa
    into v_id_tipo_ruc
  from public.documento_empresa_formato d
  where d.codigo = 'RUC'
    and d.fk_pais = v_id_pais_pe
    and d.activo = true
  limit 1;

  if v_id_tipo_ruc is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento RUC no encontrado para PE');
  end if;

  v_url := format('https://peruapi.com/api/ruc/%s', v_ruc);

  select *
    into r
  from extensions.http((
    'GET',
    v_url,
    array[('X-API-KEY', v_key)::extensions.http_header],
    null,
    null
  )::extensions.http_request);

  if r.status <> 200 then
    return jsonb_build_object('ok', false, 'status', r.status, 'error', 'http_error', 'body', coalesce(r.content,''));
  end if;

  j := (r.content)::jsonb;

  v_ok := (coalesce(j->>'code','') = '200' and upper(coalesce(j->>'mensaje','')) = 'OK');

  v_razon_social := coalesce(j->>'razon_social','');
  v_estado := nullif(coalesce(j->>'estado',''), '');
  v_condicion := nullif(coalesce(j->>'condicion',''), '');
  v_direccion := nullif(coalesce(j->>'direccion',''), '');

  v_departamento := nullif(coalesce(j->>'departamento',''), '');
  v_provincia := nullif(coalesce(j->>'provincia',''), '');
  v_distrito := nullif(coalesce(j->>'distrito',''), '');
  v_fecha_actualizacion := nullif(coalesce(j->>'fecha_actualizacion',''), '');

  -- ✅ ubigeo seguro
  v_ubigeo_txt := nullif(btrim(coalesce(j->>'ubigeo','')), '');
  v_ubigeo_int := null;
  if v_ubigeo_txt is not null and v_ubigeo_txt ~ '^[0-9]+$' then
    v_ubigeo_int := v_ubigeo_txt::int;
  end if;

  if v_ubigeo_int is not null then
    select u.id_ubigeo
      into v_id_ubigeo
    from public.ubigeo u
    where u.fk_pais = v_id_pais_pe
      and u.codigo = v_ubigeo_int
    limit 1;
  end if;

  -- buscar empresa existente
  select e.id_empresa
    into v_id_empresa
  from public.empresas e
  where e.fk_pais = v_id_pais_pe
    and e.fk_tipo_doc = v_id_tipo_ruc
    and e.numero_documento = v_ruc
  limit 1;

  if not v_ok and v_id_empresa is null then
    return jsonb_build_object('ok', false, 'error', 'ruc_no_encontrado', 'ruc', v_ruc, 'raw', j);
  end if;

  if v_id_empresa is null then
    insert into public.empresas (
      fk_pais, fk_tipo_doc, numero_documento,
      razon_social, estado, condicion, fk_ubigeo, direccion,
      columnas_extras, activo
    )
    values (
      v_id_pais_pe, v_id_tipo_ruc, v_ruc,
      nullif(v_razon_social,''), v_estado, v_condicion, v_id_ubigeo, v_direccion,
      jsonb_strip_nulls(jsonb_build_object(
        'departamento', v_departamento,
        'provincia', v_provincia,
        'distrito', v_distrito,
        'fecha_actualizacion', v_fecha_actualizacion,
        'ubigeo_text', v_ubigeo_txt,
        'raw', j
      )),
      true
    )
    returning id_empresa into v_id_empresa;
  else
    update public.empresas set
      razon_social = case when v_razon_social <> '' then v_razon_social else razon_social end,
      estado = coalesce(v_estado, estado),
      condicion = coalesce(v_condicion, condicion),
      fk_ubigeo = coalesce(v_id_ubigeo, fk_ubigeo),
      direccion = coalesce(v_direccion, direccion),
      columnas_extras = coalesce(columnas_extras, '{}'::jsonb) ||
        jsonb_strip_nulls(jsonb_build_object(
          'departamento', v_departamento,
          'provincia', v_provincia,
          'distrito', v_distrito,
          'fecha_actualizacion', v_fecha_actualizacion,
          'ubigeo_text', v_ubigeo_txt,
          'raw', j
        )),
      activo = true
    where id_empresa = v_id_empresa;
  end if;

  insert into public.verificacion_empresas (fk_empresa, verificado, fuente_verificacion, fecha_verificacion)
  values (v_id_empresa, v_ok, 'PERUAPI', now());

  return jsonb_build_object(
    'ok', v_ok,
    'id_empresa', v_id_empresa,
    'ruc', v_ruc,
    'raw', j
  );
end;
$_$;


--
-- Name: DocsEmpresaPeruRUC_router(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsEmpresaPeruRUC_router"(p_ruc text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  r1 jsonb;
  r2 jsonb;
begin
  -- 1) Intento principal: APISPERU
  begin
    r1 := public."DocsEmpresaPeruRUC_apisperu"(p_ruc);
    if coalesce((r1->>'ok')::boolean, false) then
      return jsonb_build_object(
        'ok', true,
        'fuente', 'APISPERU',
        'resultado', r1
      );
    end if;
  exception when others then
    r1 := jsonb_build_object(
      'ok', false,
      'error', 'exception',
      'detalle', sqlerrm
    );
  end;

  -- 2) Fallback: PERUAPI
  begin
    r2 := public."DocsEmpresaPeruRUC_peruapi"(p_ruc);
    if coalesce((r2->>'ok')::boolean, false) then
      return jsonb_build_object(
        'ok', true,
        'fuente', 'PERUAPI',
        'resultado', r2,
        'primer_intento', r1
      );
    end if;
  exception when others then
    r2 := jsonb_build_object(
      'ok', false,
      'error', 'exception',
      'detalle', sqlerrm
    );
  end;

  -- 3) Si ambos fallan, retorna ambos resultados para depurar
  return jsonb_build_object(
    'ok', false,
    'fuente', null,
    'primer_intento', r1,
    'segundo_intento', r2
  );
end;
$$;


--
-- Name: DocsIdPeruDNI_apisperu(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsIdPeruDNI_apisperu"(p_dni text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $$declare
  v_dni text := trim(coalesce(p_dni,''));
  v_key text;
  v_url text;
  r record;
  j jsonb;
  v_ok boolean := false;
  v_id_pais_pe uuid;
  v_id_tipo_dni uuid;
  v_id_persona uuid;
  v_id_persona_doc uuid;
  v_persona_tmp uuid;
  v_apellido_paterno text;
  v_apellido_materno text;
  v_nombres text;
  v_cod_verifica text;
begin
  if v_dni = '' then raise exception 'dni requerido'; end if;

  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'apisperu' order by created_at desc limit 1;
  if v_key is null then raise exception 'Secret Vault no encontrado: apisperu'; end if;

  select id_pais into v_id_pais_pe from public.paises where iso2 = 'PE';
  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  select d.id_doc into v_id_tipo_dni from public.documentos_identidad d where d.codigo = 'DNI' and d.fk_pais_aplicacion = v_id_pais_pe;
  if v_id_tipo_dni is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento DNI no encontrado para PE');
  end if;

  v_url := format('https://dniruc.apisperu.com/api/v1/dni/%s?token=%s', v_dni, v_key);
  select * into r from extensions.http(('GET', v_url, null, null, null)::extensions.http_request);

  if r.status <> 200 then
    return jsonb_build_object('ok', false, 'status', r.status, 'error', 'http_error', 'body', coalesce(r.content,''));
  end if;

  j := (r.content)::jsonb;
  v_nombres := coalesce(j->>'nombres','');
  v_apellido_paterno := coalesce(j->>'apellidoPaterno','');
  v_apellido_materno := nullif(coalesce(j->>'apellidoMaterno',''), '');
  v_cod_verifica := nullif(coalesce(j->>'codVerifica',''), '');
  v_ok := (v_nombres <> '' and v_apellido_paterno <> '');

  select pd.fk_persona, pd.id_persona_doc into v_id_persona, v_id_persona_doc
  from public.persona_documentos pd
  where pd.fk_pais_emisor = v_id_pais_pe and pd.fk_tipo_doc = v_id_tipo_dni and pd.num_documento = v_dni;

  if not v_ok and v_id_persona is null then
    return jsonb_build_object('ok', false, 'error', 'dni_no_encontrado', 'dni', v_dni);
  end if;

  if v_id_persona is null then
    insert into public.personas (fk_pais, nombres, apellido_paterno, apellido_materno, activo)
    values (v_id_pais_pe, v_nombres, v_apellido_paterno, v_apellido_materno, false)
    returning id_persona into v_persona_tmp;

    insert into public.persona_documentos (fk_persona, fk_pais_emisor, fk_tipo_doc, num_documento, cod_verificacion, activo)
    values (v_persona_tmp, v_id_pais_pe, v_id_tipo_dni, v_dni, v_cod_verifica, true)
    ON CONFLICT (fk_pais_emisor, fk_tipo_doc, num_documento)
    DO UPDATE SET
      cod_verificacion = coalesce(excluded.cod_verificacion, public.persona_documentos.cod_verificacion),
      activo = true
    RETURNING id_persona_doc, fk_persona INTO v_id_persona_doc, v_id_persona;

    if v_id_persona <> v_persona_tmp then
      update public.personas set activo = false where id_persona = v_persona_tmp;
    end if;
  else
    update public.personas set
      nombres = case when v_nombres <> '' then v_nombres else nombres end,
      apellido_paterno = case when v_apellido_paterno <> '' then v_apellido_paterno else apellido_paterno end,
      apellido_materno = coalesce(v_apellido_materno, apellido_materno)
    where id_persona = v_id_persona;

    update public.persona_documentos set cod_verificacion = coalesce(v_cod_verifica, cod_verificacion), activo = true
    where id_persona_doc = v_id_persona_doc;
  end if;

  insert into public.verificacion_docs_id (fk_persona_doc, verificado, fuente_verificacion, fecha_verificacion)
  values (v_id_persona_doc, v_ok, 'APISPERU', now());

  return jsonb_build_object('ok', v_ok, 'id_persona', v_id_persona, 'id_persona_doc', v_id_persona_doc, 'dni', v_dni, 'raw', j);
end;$$;


--
-- Name: DocsIdPeruDNI_consultor(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsIdPeruDNI_consultor"(p_dni text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $$declare
  v_dni text := trim(coalesce(p_dni,''));
  v_id_pais_pe uuid;
  v_id_tipo_dni uuid;
  v_id_persona uuid;
  v_id_persona_doc uuid;
  v_ult_ok timestamptz;
  r_refresh jsonb;
  p_row jsonb;
  d_row jsonb;
begin
  if v_dni = '' then raise exception 'dni requerido'; end if;

  select id_pais into v_id_pais_pe from public.paises where iso2 = 'PE';
  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  select d.id_doc into v_id_tipo_dni from public.documentos_identidad d where d.codigo = 'DNI' and d.fk_pais_aplicacion = v_id_pais_pe;
  if v_id_tipo_dni is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento DNI no encontrado para PE');
  end if;

  select pd.fk_persona, pd.id_persona_doc into v_id_persona, v_id_persona_doc
  from public.persona_documentos pd
  where pd.fk_pais_emisor = v_id_pais_pe
    and pd.fk_tipo_doc = v_id_tipo_dni
    and pd.num_documento = v_dni
    and pd.activo = true;

  if v_id_persona_doc is null then
    r_refresh := public."DocsIdPeruDNI_router"(v_dni);
    return jsonb_build_object('ok', true, 'modo', 'refresh', 'resultado', r_refresh);
  end if;

  select max(v.fecha_verificacion) into v_ult_ok from public.verificacion_docs_id v
  where v.fk_persona_doc = v_id_persona_doc and v.verificado = true;

  if v_ult_ok is null or v_ult_ok < (now() - interval '2 years') then
    r_refresh := public."DocsIdPeruDNI_router"(v_dni);
    if coalesce((r_refresh->>'ok')::boolean, false) then
      return jsonb_build_object('ok', true, 'modo', 'refresh', 'resultado', r_refresh);
    end if;
  end if;

  select jsonb_build_object('id_persona', p.id_persona, 'nombres', p.nombres, 'apellido_paterno', p.apellido_paterno, 'apellido_materno', p.apellido_materno)
  into p_row from public.personas p where p.id_persona = v_id_persona;

  select jsonb_build_object('id_persona_doc', d.id_persona_doc, 'num_documento', d.num_documento)
  into d_row from public.persona_documentos d where d.id_persona_doc = v_id_persona_doc;

  return jsonb_build_object('ok', true, 'modo', 'cache', 'dni', v_dni, 'ultima_verificacion_ok', v_ult_ok, 'persona', p_row, 'documento', d_row);
end;$$;


--
-- Name: DocsIdPeruDNI_peruapi(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsIdPeruDNI_peruapi"(p_dni text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $$declare
  v_dni text := trim(coalesce(p_dni,''));
  v_key text;
  v_url text;
  r record;
  j jsonb;
  v_ok boolean := false;
  v_id_pais_pe uuid;
  v_id_tipo_dni uuid;
  v_id_persona uuid;
  v_id_persona_doc uuid;
  v_persona_tmp uuid;
  v_dv text;
  v_apellido_paterno text;
  v_apellido_materno text;
  v_nombres text;
begin
  if v_dni = '' then raise exception 'dni requerido'; end if;

  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'peruapi' order by created_at desc limit 1;
  if v_key is null then raise exception 'Secret Vault no encontrado: peruapi'; end if;

  select id_pais into v_id_pais_pe from public.paises where iso2 = 'PE';
  if v_id_pais_pe is null then
    return jsonb_build_object('ok', false, 'error', 'País PE no configurado en tabla paises');
  end if;

  select d.id_doc into v_id_tipo_dni from public.documentos_identidad d where d.codigo = 'DNI' and d.fk_pais_aplicacion = v_id_pais_pe;
  if v_id_tipo_dni is null then
    return jsonb_build_object('ok', false, 'error', 'Tipo de documento DNI no encontrado para PE');
  end if;

  v_url := format('https://peruapi.com/api/dni/%s', v_dni);
  select * into r from extensions.http(('GET', v_url, array[('X-API-KEY', v_key)::extensions.http_header], null, null)::extensions.http_request);

  if r.status <> 200 then
    return jsonb_build_object('ok', false, 'status', r.status, 'error', 'http_error', 'body', coalesce(r.content,''));
  end if;

  j := (r.content)::jsonb;
  v_ok := (coalesce(j->>'code','') = '200' and upper(coalesce(j->>'mensaje','')) = 'OK');
  v_dv := nullif(coalesce(j->>'dv',''), '');
  v_apellido_paterno := coalesce(j->>'apellido_paterno','');
  v_apellido_materno := nullif(coalesce(j->>'apellido_materno',''), '');
  v_nombres := coalesce(j->>'nombres','');

  select pd.fk_persona, pd.id_persona_doc into v_id_persona, v_id_persona_doc
  from public.persona_documentos pd
  where pd.fk_pais_emisor = v_id_pais_pe and pd.fk_tipo_doc = v_id_tipo_dni and pd.num_documento = v_dni;

  if not v_ok and v_id_persona is null then
    return jsonb_build_object('ok', false, 'error', 'dni_no_encontrado', 'dni', v_dni);
  end if;

  if v_id_persona is null then
    insert into public.personas (fk_pais, nombres, apellido_paterno, apellido_materno, activo)
    values (v_id_pais_pe, v_nombres, v_apellido_paterno, v_apellido_materno, false)
    returning id_persona into v_persona_tmp;

    insert into public.persona_documentos (fk_persona, fk_pais_emisor, fk_tipo_doc, num_documento, cod_verificacion, activo)
    values (v_persona_tmp, v_id_pais_pe, v_id_tipo_dni, v_dni, v_dv, true)
    ON CONFLICT (fk_pais_emisor, fk_tipo_doc, num_documento)
    DO UPDATE SET
      cod_verificacion = coalesce(excluded.cod_verificacion, public.persona_documentos.cod_verificacion),
      activo = true
    RETURNING id_persona_doc, fk_persona INTO v_id_persona_doc, v_id_persona;

    if v_id_persona <> v_persona_tmp then
      update public.personas set activo = false where id_persona = v_persona_tmp;
    end if;
  else
    update public.personas set
      nombres = case when v_nombres <> '' then v_nombres else nombres end,
      apellido_paterno = case when v_apellido_paterno <> '' then v_apellido_paterno else apellido_paterno end,
      apellido_materno = coalesce(v_apellido_materno, apellido_materno)
    where id_persona = v_id_persona;

    update public.persona_documentos set cod_verificacion = coalesce(v_dv, cod_verificacion), activo = true
    where id_persona_doc = v_id_persona_doc;
  end if;

  insert into public.verificacion_docs_id (fk_persona_doc, verificado, fuente_verificacion, fecha_verificacion)
  values (v_id_persona_doc, v_ok, 'PERUAPI', now());

  return jsonb_build_object('ok', v_ok, 'id_persona', v_id_persona, 'id_persona_doc', v_id_persona_doc, 'dni', v_dni, 'dv', v_dv, 'raw', j);
end;$$;


--
-- Name: DocsIdPeruDNI_router(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public."DocsIdPeruDNI_router"(p_dni text) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions', 'vault'
    AS $$
declare
  r1 jsonb;
  r2 jsonb;
begin
  -- 1) Intento principal: PeruAPI
  begin
    r1 := public."DocsIdPeruDNI_peruapi"(p_dni);
    if coalesce((r1->>'ok')::boolean, false) then
      return jsonb_build_object(
        'ok', true,
        'fuente', 'PERUAPI',
        'resultado', r1
      );
    end if;
  exception when others then
    r1 := jsonb_build_object(
      'ok', false,
      'error', 'exception',
      'detalle', sqlerrm
    );
  end;

  -- 2) Fallback: APISPERU
  begin
    r2 := public."DocsIdPeruDNI_apisperu"(p_dni);
    if coalesce((r2->>'ok')::boolean, false) then
      return jsonb_build_object(
        'ok', true,
        'fuente', 'APISPERU',
        'resultado', r2,
        'primer_intento', r1
      );
    end if;
  exception when others then
    r2 := jsonb_build_object(
      'ok', false,
      'error', 'exception',
      'detalle', sqlerrm
    );
  end;

  -- 3) Si ambos fallan, retorna ambos resultados para depurar
  return jsonb_build_object(
    'ok', false,
    'fuente', null,
    'primer_intento', r1,
    'segundo_intento', r2
  );
end;
$$;


--
-- Name: asistencia_set_orden(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.asistencia_set_orden() RETURNS trigger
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

  -- Evitar conflictos concurrentes
  perform pg_advisory_xact_lock(
    hashtextextended(new.fk_credencial::text || v_dia::text,0)
  );

  -- Calcular siguiente orden del día
  select coalesce(max(a.orden),0) + 1
  into v_next
  from public.asistencia a
  where a.fk_credencial = new.fk_credencial
  and a.fecha_hora::date = v_dia;

  new.orden := v_next;

  return new;

end;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: asistencia; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.asistencia (
    id_asistencia uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_sede uuid,
    fk_equipo_control uuid,
    fk_credencial uuid,
    fecha_hora timestamp without time zone,
    metodo text,
    orden smallint
);


--
-- Name: contrato; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.contrato (
    id_contrato bigint NOT NULL,
    fk_trabajador uuid NOT NULL,
    cargo text NOT NULL,
    tipo_contrato text,
    fecha_inicio date DEFAULT now() NOT NULL,
    fecha_fin date,
    remuneracion real,
    frecuencia_pago text,
    fk_moneda uuid,
    documento_url text,
    observacion text,
    columnas_extras jsonb,
    turno text,
    modalidad text,
    sistema text
);


--
-- Name: TABLE contrato; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.contrato IS 'Poner alerta cuando esté por finalizar un contrato, y un boton de despedida o renuncia en la ui y poner el link en columnas extras, así se guarda la carta de renuncia y/o despido, como url y motivo.';


--
-- Name: COLUMN contrato.modalidad; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.contrato.modalidad IS 'Presencial, Semipresencial, Remoto';


--
-- Name: COLUMN contrato.sistema; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.contrato.sistema IS 'L-V (5d/S), L-S(6d/S), 15*7,';


--
-- Name: contrato_id_contrato_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.contrato ALTER COLUMN id_contrato ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.contrato_id_contrato_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: credenciales_acceso; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.credenciales_acceso (
    id_credencial uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_trabajador uuid NOT NULL,
    "tecnología" text NOT NULL,
    valor text NOT NULL,
    "contraseña" text,
    activo boolean DEFAULT true NOT NULL
);


--
-- Name: TABLE credenciales_acceso; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.credenciales_acceso IS 'QRCode, BarCode, NFC, RFID, Huella, Etc';


--
-- Name: documento_empresa_formato; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.documento_empresa_formato (
    id_doc_empresa uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_pais uuid NOT NULL,
    codigo character varying NOT NULL,
    nombre text NOT NULL,
    regex_validacion text NOT NULL,
    ejemplo text,
    mensaje_error text,
    activo boolean DEFAULT true NOT NULL
);


--
-- Name: documentos_identidad; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.documentos_identidad (
    id_doc uuid DEFAULT gen_random_uuid() NOT NULL,
    codigo character varying(20) NOT NULL,
    nombre_documento text NOT NULL,
    fk_pais_aplicacion uuid,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT documentos_identidad_codigo_chk CHECK (((codigo)::text = upper((codigo)::text)))
);


--
-- Name: documentos_identidad_formatos; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.documentos_identidad_formatos (
    id_formato_doc uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_doc uuid NOT NULL,
    nombre_formato text NOT NULL,
    regex_validacion text NOT NULL,
    ejemplo text,
    mensaje_error text NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    orden integer DEFAULT 1 NOT NULL
);


--
-- Name: empresas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.empresas (
    id_empresa uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_pais uuid NOT NULL,
    fk_tipo_doc uuid NOT NULL,
    numero_documento text NOT NULL,
    razon_social text NOT NULL,
    nombre_comercial text,
    estado text,
    condicion text,
    fk_ubigeo uuid,
    direccion text,
    columnas_extras jsonb,
    fk_responsable text,
    celular text,
    email text,
    pagina_web text,
    logo_url text,
    activo boolean DEFAULT true
);


--
-- Name: equipos_control; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.equipos_control (
    id_equipo_control uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_empresa uuid NOT NULL,
    fk_sede uuid,
    nombre text,
    ubicacion text,
    id_equipo_fabrica text,
    tipo_equipo_control text,
    codigo_equipo_control text,
    direccion_mac text,
    activo boolean DEFAULT true,
    observaciones text,
    fk_area_asociada text,
    fk_equipo_asociado text
);


--
-- Name: TABLE equipos_control; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON TABLE public.equipos_control IS 'asistencia, visión computacional, receptores lora, trackers, etc';


--
-- Name: idiomas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.idiomas (
    codigo character varying(10) NOT NULL,
    nombre_idioma text NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT idiomas_codigo_chk CHECK (((codigo)::text = lower((codigo)::text)))
);


--
-- Name: monedas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.monedas (
    id_moneda uuid DEFAULT gen_random_uuid() NOT NULL,
    codigo character(3) NOT NULL,
    nombre_moneda text NOT NULL,
    simbolo text,
    decimales smallint DEFAULT 2 NOT NULL,
    activo boolean DEFAULT true NOT NULL,
    fk_pais_emisor uuid,
    CONSTRAINT monedas_codigo_chk CHECK (((codigo)::text = upper((codigo)::text))),
    CONSTRAINT monedas_decimales_chk CHECK (((decimales >= 0) AND (decimales <= 6)))
);


--
-- Name: niveles_ubigeo; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.niveles_ubigeo (
    id_nivel_ubigeo uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_pais uuid DEFAULT gen_random_uuid(),
    nombre_nivel text NOT NULL,
    nivel bigint NOT NULL,
    activo boolean DEFAULT true NOT NULL
);


--
-- Name: paises; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.paises (
    id_pais uuid DEFAULT gen_random_uuid() NOT NULL,
    iso2 character(2) NOT NULL,
    iso3 character(3) NOT NULL,
    nombre_pais text NOT NULL,
    prefijo_tel text,
    fk_moneda_pred character(3),
    activo boolean DEFAULT true NOT NULL,
    fk_idioma_pred character varying(10),
    CONSTRAINT paises_iso2_chk CHECK (((iso2)::text = upper((iso2)::text))),
    CONSTRAINT paises_iso3_chk CHECK (((iso3)::text = upper((iso3)::text))),
    CONSTRAINT paises_moneda_pred_chk CHECK (((fk_moneda_pred IS NULL) OR ((fk_moneda_pred)::text = upper((fk_moneda_pred)::text))))
);


--
-- Name: persona_documentos; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.persona_documentos (
    id_persona_doc uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_persona uuid NOT NULL,
    fk_pais_emisor uuid NOT NULL,
    fk_tipo_doc uuid NOT NULL,
    num_documento text NOT NULL,
    cod_verificacion text,
    activo boolean DEFAULT true NOT NULL
);


--
-- Name: personas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.personas (
    id_persona uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_pais uuid NOT NULL,
    nombres text NOT NULL,
    apellido_paterno text NOT NULL,
    apellido_materno text,
    fecha_nacimiento date,
    genero character varying(20),
    activo boolean DEFAULT true NOT NULL,
    CONSTRAINT personas_genero_chk CHECK (((genero IS NULL) OR ((genero)::text = ANY ((ARRAY['M'::character varying, 'F'::character varying, 'X'::character varying, 'NO_ESPECIFICA'::character varying])::text[]))))
);


--
-- Name: relacion_empresas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.relacion_empresas (
    id_relacion_empresas uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_empresa_origen uuid,
    fk_empresa_destino uuid,
    tipo_relacion text,
    permisos_visualizacion jsonb DEFAULT '[]'::jsonb NOT NULL,
    permisos_edicion jsonb DEFAULT '[]'::jsonb NOT NULL,
    vigente_desde date,
    vigente_hasta date,
    CONSTRAINT relacion_empresas_edicion_subset_chk CHECK ((permisos_edicion <@ permisos_visualizacion)),
    CONSTRAINT relacion_empresas_no_self_chk CHECK ((fk_empresa_origen <> fk_empresa_destino))
);


--
-- Name: sedes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sedes (
    id_sede uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_empresa uuid NOT NULL,
    nombre text NOT NULL,
    tipo_sede text,
    fk_responsable text,
    celular text,
    email text,
    pagina_web text,
    logo_url text,
    fk_ubigeo uuid,
    direccion text,
    columnas_extras jsonb,
    activo boolean DEFAULT true,
    zona_horaria text
);


--
-- Name: tablas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.tablas (
    id_tabla bigint NOT NULL,
    nombre text NOT NULL,
    modulo text,
    edicion boolean DEFAULT false NOT NULL
);


--
-- Name: tablas_id_tabla_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.tablas ALTER COLUMN id_tabla ADD GENERATED BY DEFAULT AS IDENTITY (
    SEQUENCE NAME public.tablas_id_tabla_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: trabajadores; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.trabajadores (
    id_trabajador uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_persona uuid,
    fk_sede uuid,
    celular text,
    email text,
    fk_contacto_emergencia text,
    fk_referido text,
    observaciones text,
    fotografia_url text,
    columnas_extras jsonb,
    fk_ubigeo uuid,
    direccion text
);


--
-- Name: ubigeo; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ubigeo (
    id_ubigeo uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_pais uuid,
    fk_nivel uuid,
    fk_padre uuid,
    nombre text,
    codigo integer,
    codigos_adicionales jsonb,
    activo boolean DEFAULT true
);


--
-- Name: unir_personas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.unir_personas (
    id_union uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_persona_origen uuid NOT NULL,
    fk_persona_destino uuid NOT NULL,
    motivo text,
    CONSTRAINT unir_personas_distintas_chk CHECK ((fk_persona_origen <> fk_persona_destino))
);


--
-- Name: v_empresas; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_empresas AS
 WITH RECURSIVE ancestros AS (
         SELECT u.id_ubigeo,
            u.fk_padre,
            u.fk_nivel,
            u.nombre,
            u.id_ubigeo AS origen
           FROM public.ubigeo u
        UNION ALL
         SELECT p_1.id_ubigeo,
            p_1.fk_padre,
            p_1.fk_nivel,
            p_1.nombre,
            a.origen
           FROM (ancestros a
             JOIN public.ubigeo p_1 ON ((p_1.id_ubigeo = a.fk_padre)))
        ), ubigeo_armado AS (
         SELECT a.origen AS id_ubigeo,
            json_agg(json_build_object(n.nombre_nivel, a.nombre) ORDER BY n.nivel) AS ubigeo
           FROM (ancestros a
             JOIN public.niveles_ubigeo n ON ((n.id_nivel_ubigeo = a.fk_nivel)))
          GROUP BY a.origen
        )
 SELECT e.id_empresa,
    p.nombre_pais,
    def.codigo AS tipo_documento,
    e.numero_documento,
    e.razon_social,
    e.nombre_comercial,
    e.estado,
    e.condicion,
    ua.ubigeo,
    e.direccion,
    e.celular,
    e.email,
    e.pagina_web,
    e.logo_url,
    e.activo,
    e.columnas_extras
   FROM (((public.empresas e
     LEFT JOIN public.paises p ON ((p.id_pais = e.fk_pais)))
     LEFT JOIN public.documento_empresa_formato def ON ((def.id_doc_empresa = e.fk_tipo_doc)))
     LEFT JOIN ubigeo_armado ua ON ((ua.id_ubigeo = e.fk_ubigeo)))
  ORDER BY e.razon_social;


--
-- Name: verificacion_docs_id; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.verificacion_docs_id (
    id_verificacion uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_persona_doc uuid NOT NULL,
    verificado boolean NOT NULL,
    fuente_verificacion text,
    fecha_verificacion timestamp with time zone DEFAULT now()
);


--
-- Name: verificacion_empresas; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.verificacion_empresas (
    id_verificacion_empresa uuid DEFAULT gen_random_uuid() NOT NULL,
    fk_empresa uuid,
    verificado boolean,
    fuente_verificacion text,
    fecha_verificacion timestamp with time zone
);


--
-- PostgreSQL database dump complete
--

\unrestrict 6UGXgEAnQowCqu0By9fzda09LC4Gox9T52vqOpX2BrwTOg20HnkQMPUi4y5vHP5

