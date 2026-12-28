-- multiproject: run once, as the cluster superuser, inside a NEW project
-- database and BEFORE the InsForge backend runs its migrations there.
--
-- pg_cron can only live in one database per cluster (cron.database_name, here
-- `postgres`). InsForge migrations and functions call cron.schedule,
-- cron.unschedule and read cron.job / cron.job_run_details as if pg_cron were
-- local. This file creates a `cron` schema with those same names that forwards
-- to the real pg_cron through dblink, scoped to the current database:
--   * jobs are created with cron.schedule_in_database(..., current_database(),
--     <database owner>), so they run here, as this project's role;
--   * job names are stored as '<database>:<name>' so two projects can both
--     have e.g. 'realtime-message-retention';
--   * a project only sees and removes its own jobs and run details.
-- Migration 021 skips CREATE EXTENSION pg_cron when this schema exists.

-- Private helper schema: dblink and the connection helper, not for apps.
CREATE SCHEMA IF NOT EXISTS mp;
REVOKE ALL ON SCHEMA mp FROM PUBLIC;
CREATE EXTENSION IF NOT EXISTS dblink WITH SCHEMA mp;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA mp FROM PUBLIC;

-- One persistent connection per session to the cron database. Superusers may
-- use dblink without a password; inside the container localhost is trusted.
CREATE OR REPLACE FUNCTION mp.cron_conn() RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF NOT ('mp_cron' = ANY (COALESCE(mp.dblink_get_connections(), '{}'::text[]))) THEN
    PERFORM mp.dblink_connect('mp_cron', 'dbname=postgres user=postgres');
  END IF;
  RETURN 'mp_cron';
END $$;

CREATE OR REPLACE FUNCTION mp.db_owner() RETURNS text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
  SELECT pg_get_userbyid(datdba)::text FROM pg_database WHERE datname = current_database()
$$;

CREATE SCHEMA IF NOT EXISTS cron;

-- cron.schedule(job_name, schedule, command): create or update a named job.
CREATE OR REPLACE FUNCTION cron.schedule(job_name text, schedule text, command text)
RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_id bigint;
BEGIN
  SELECT t.id INTO v_id FROM mp.dblink(mp.cron_conn(), format(
    'SELECT cron.schedule_in_database(%L, %L, %L, %L, %L)',
    current_database() || ':' || job_name, schedule, command,
    current_database(), mp.db_owner()
  )) AS t(id bigint);
  RETURN v_id;
END $$;

-- cron.schedule(schedule, command): unnamed job (stored as '<db>:~<uuid>').
CREATE OR REPLACE FUNCTION cron.schedule(schedule text, command text)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT cron.schedule('~' || gen_random_uuid()::text, schedule, command)
$$;

CREATE OR REPLACE FUNCTION cron.unschedule(job_id bigint)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_ok boolean;
BEGIN
  SELECT t.ok INTO v_ok FROM mp.dblink(mp.cron_conn(), format(
    'SELECT cron.unschedule(jobid) FROM cron.job WHERE jobid = %s AND database = %L',
    job_id, current_database()
  )) AS t(ok boolean);
  IF v_ok IS NULL THEN
    RAISE EXCEPTION 'could not find valid entry for job %', job_id;
  END IF;
  RETURN v_ok;
END $$;

CREATE OR REPLACE FUNCTION cron.unschedule(job_name text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_ok boolean;
BEGIN
  SELECT t.ok INTO v_ok FROM mp.dblink(mp.cron_conn(), format(
    'SELECT cron.unschedule(jobid) FROM cron.job WHERE jobname = %L AND database = %L',
    current_database() || ':' || job_name, current_database()
  )) AS t(ok boolean);
  IF v_ok IS NULL THEN
    RAISE EXCEPTION 'could not find valid entry for job ''%''', job_name;
  END IF;
  RETURN v_ok;
END $$;

-- cron.job: this database's jobs, with the '<db>:' prefix removed from names.
CREATE OR REPLACE FUNCTION mp.cron_jobs()
RETURNS TABLE (jobid bigint, schedule text, command text, nodename text, nodeport int,
               database text, username text, active boolean, jobname text)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT t.jobid, t.schedule, t.command, t.nodename, t.nodeport, t.database, t.username, t.active,
         CASE WHEN t.jobname IS NULL OR t.jobname LIKE current_database() || ':~%' THEN NULL
              ELSE substr(t.jobname, length(current_database()) + 2) END
  FROM mp.dblink(mp.cron_conn(), format(
    'SELECT jobid, schedule, command, nodename, nodeport, database, username, active, jobname
       FROM cron.job WHERE database = %L', current_database()
  )) AS t(jobid bigint, schedule text, command text, nodename text, nodeport int,
          database text, username text, active boolean, jobname text)
$$;

CREATE OR REPLACE VIEW cron.job AS SELECT * FROM mp.cron_jobs();

-- cron.job_run_details: this database's run log. DELETE is forwarded (used by
-- the retention job from migration 067).
CREATE OR REPLACE FUNCTION mp.cron_run_details()
RETURNS TABLE (jobid bigint, runid bigint, job_pid int, database text, username text,
               command text, status text, return_message text,
               start_time timestamptz, end_time timestamptz)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
  SELECT * FROM mp.dblink(mp.cron_conn(), format(
    'SELECT jobid, runid, job_pid, database, username, command, status, return_message,
            start_time, end_time
       FROM cron.job_run_details WHERE database = %L', current_database()
  )) AS t(jobid bigint, runid bigint, job_pid int, database text, username text,
          command text, status text, return_message text,
          start_time timestamptz, end_time timestamptz)
$$;

CREATE OR REPLACE VIEW cron.job_run_details AS SELECT * FROM mp.cron_run_details();

CREATE OR REPLACE FUNCTION mp.cron_run_details_delete() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  PERFORM mp.dblink_exec(mp.cron_conn(), format(
    'DELETE FROM cron.job_run_details WHERE runid = %s AND database = %L',
    OLD.runid, current_database()));
  RETURN OLD;
END $$;

DROP TRIGGER IF EXISTS cron_run_details_delete ON cron.job_run_details;
CREATE TRIGGER cron_run_details_delete INSTEAD OF DELETE ON cron.job_run_details
  FOR EACH ROW EXECUTE FUNCTION mp.cron_run_details_delete();

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA mp FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA cron FROM PUBLIC;
