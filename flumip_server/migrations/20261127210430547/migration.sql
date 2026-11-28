BEGIN;

--
-- ACTION ALTER TABLE
--
ALTER TABLE "settings" DROP COLUMN "demoMode";
--
-- ⚠️ Hand-edited: the generator drops "demoModeRetentionHours" and adds
-- "projectRetentionHours" with its default, which would reset a public
-- instance's chosen window to 48 hours. Same type, same default, so a rename
-- keeps the value.
--
ALTER TABLE "settings" RENAME COLUMN "demoModeRetentionHours" TO "projectRetentionHours";

--
-- ⚠️ Hand-added, as in 20260806200647661: DemoModeCleanupFutureCall became
-- ProjectCleanupFutureCall, so calls already queued under the old name would
-- fire against a handler that no longer exists and every guest project
-- scheduled before this upgrade would never be deleted.
--
UPDATE "serverpod_future_call"
   SET "name" = 'ProjectCleanupRunFutureCall'
 WHERE "name" = 'DemoModeCleanupRunFutureCall';

--
-- MIGRATION VERSION FOR flumip
--
INSERT INTO "serverpod_migrations" ("module", "version", "timestamp")
    VALUES ('flumip', '20261127210430547', now())
    ON CONFLICT ("module")
    DO UPDATE SET "version" = '20261127210430547', "timestamp" = now();

--
-- MIGRATION VERSION FOR serverpod
--
INSERT INTO "serverpod_migrations" ("module", "version", "timestamp")
    VALUES ('serverpod', '20260824182259319', now())
    ON CONFLICT ("module")
    DO UPDATE SET "version" = '20260824182259319', "timestamp" = now();


COMMIT;
