-- Apply as the database migration identity BEFORE deploying the Core worker.
-- Keep these claims for as long as messages/outbox events can be replayed.
-- A claim represents an attempted send, not a delivery acknowledgement.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY

CREATE TABLE IF NOT EXISTS notification.chat_push_delivery (
    chat_push_delivery_pk bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    message_id varchar(64) NOT NULL,
    recipient_member_id varchar(64) NOT NULL,
    device_id varchar(64) NOT NULL,
    claimed_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_by varchar(64) NOT NULL,
    updated_by varchar(64) NOT NULL,
    row_version bigint NOT NULL DEFAULT 1,
    CONSTRAINT uq_chat_push_delivery UNIQUE (message_id, recipient_member_id, device_id)
);

CREATE OR REPLACE TRIGGER set_row_version
BEFORE UPDATE ON notification.chat_push_delivery
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();

CREATE OR REPLACE TRIGGER set_audit_actor
BEFORE INSERT OR UPDATE ON notification.chat_push_delivery
FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor();

GRANT INSERT ON notification.chat_push_delivery TO olga_dml_writer;
GRANT USAGE ON SEQUENCE notification.chat_push_delivery_chat_push_delivery_pk_seq TO olga_dml_writer;
-- END FULL SETUP BODY

COMMIT;
