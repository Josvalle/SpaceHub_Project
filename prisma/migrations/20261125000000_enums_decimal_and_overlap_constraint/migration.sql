CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TYPE "Role" AS ENUM ('member', 'admin');
CREATE TYPE "SpaceType" AS ENUM ('desk', 'private_room', 'suite');
CREATE TYPE "BookingStatus" AS ENUM ('pending', 'confirmed', 'canceled');
CREATE TYPE "Plan" AS ENUM ('basic', 'pro', 'enterprise');

CREATE TABLE "MigrationLog" (
    "id" SERIAL NOT NULL,
    "tableName" TEXT NOT NULL,
    "recordId" INTEGER NOT NULL,
    "field" TEXT NOT NULL,
    "oldValue" TEXT,
    "newValue" TEXT,
    "reason" TEXT NOT NULL,
    "createdAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT "MigrationLog_pkey" PRIMARY KEY ("id")
);

CREATE FUNCTION "normalize_key"(value TEXT) RETURNS TEXT AS $$
    SELECT lower(regexp_replace(trim(coalesce(value, '')), '[\s-]+', '_', 'g'))
$$ LANGUAGE SQL IMMUTABLE;

WITH fixed AS (
    SELECT "id", "role" AS old_value,
        CASE WHEN "normalize_key"("role") IN ('admin', 'administrator', 'administrador') THEN 'admin' ELSE 'member' END AS new_value
    FROM "User"
), changed AS (
    UPDATE "User" u SET "role" = f.new_value
    FROM fixed f
    WHERE u."id" = f."id" AND u."role" IS DISTINCT FROM f.new_value
    RETURNING u."id", f.old_value, f.new_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'User', "id", 'role', old_value, new_value, 'role normalized to enum' FROM changed;

WITH fixed AS (
    SELECT "id", "type" AS old_value,
        CASE
            WHEN "normalize_key"("type") IN ('desk', 'escritorio', 'hot_desk', 'hotdesk', 'coworking') THEN 'desk'
            WHEN "normalize_key"("type") IN ('private_room', 'privateroom', 'room', 'sala', 'sala_privada', 'oficina', 'meeting_room', 'sala_de_reuniones') THEN 'private_room'
            WHEN "normalize_key"("type") IN ('suite', 'suite_privada', 'oficina_privada') THEN 'suite'
            ELSE 'desk'
        END AS new_value
    FROM "Space"
), changed AS (
    UPDATE "Space" s SET "type" = f.new_value
    FROM fixed f
    WHERE s."id" = f."id" AND s."type" IS DISTINCT FROM f.new_value
    RETURNING s."id", f.old_value, f.new_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Space', "id", 'type', old_value, new_value, 'type normalized to enum' FROM changed;

WITH fixed AS (
    SELECT "id", "status" AS old_value,
        CASE
            WHEN "normalize_key"("status") IN ('confirmed', 'confirmado', 'confirmada', 'active', 'activa', 'booked') THEN 'confirmed'
            WHEN "normalize_key"("status") IN ('canceled', 'cancelled', 'cancelado', 'cancelada') THEN 'canceled'
            ELSE 'pending'
        END AS new_value
    FROM "Booking"
), changed AS (
    UPDATE "Booking" b SET "status" = f.new_value
    FROM fixed f
    WHERE b."id" = f."id" AND b."status" IS DISTINCT FROM f.new_value
    RETURNING b."id", f.old_value, f.new_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Booking', "id", 'status', old_value, new_value, 'status normalized to enum' FROM changed;

WITH fixed AS (
    SELECT "id", "plan" AS old_value,
        CASE
            WHEN "normalize_key"("plan") IN ('pro', 'premium') THEN 'pro'
            WHEN "normalize_key"("plan") IN ('enterprise', 'empresa', 'empresarial', 'business') THEN 'enterprise'
            ELSE 'basic'
        END AS new_value
    FROM "Membership"
), changed AS (
    UPDATE "Membership" m SET "plan" = f.new_value
    FROM fixed f
    WHERE m."id" = f."id" AND m."plan" IS DISTINCT FROM f.new_value
    RETURNING m."id", f.old_value, f.new_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Membership', "id", 'plan', old_value, new_value, 'plan normalized to enum' FROM changed;

WITH fixed AS (
    SELECT b."id", b."totalPrice" AS old_value,
        ROUND(s."pricePerHour" * EXTRACT(EPOCH FROM (b."endTime" - b."startTime")) / 3600, 2)::TEXT AS new_value
    FROM "Booking" b
    JOIN "Space" s ON s."id" = b."spaceId"
    WHERE trim(b."totalPrice") !~ '^-?[0-9]+(\.[0-9]+)?$'
), changed AS (
    UPDATE "Booking" b SET "totalPrice" = f.new_value
    FROM fixed f
    WHERE b."id" = f."id"
    RETURNING b."id", f.old_value, f.new_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Booking', "id", 'totalPrice', old_value, new_value, 'invalid price, recalculated from space price' FROM changed;

DROP FUNCTION "normalize_key"(TEXT);

ALTER TABLE "User" ALTER COLUMN "role" DROP DEFAULT;
ALTER TABLE "User" ALTER COLUMN "role" TYPE "Role" USING "role"::"Role";
ALTER TABLE "User" ALTER COLUMN "role" SET DEFAULT 'member';

ALTER TABLE "Space" ALTER COLUMN "type" TYPE "SpaceType" USING "type"::"SpaceType";
ALTER TABLE "Space" ALTER COLUMN "pricePerHour" TYPE DECIMAL(10,2);
ALTER TABLE "Space" ADD COLUMN "location" TEXT NOT NULL DEFAULT 'Sin asignar';
ALTER TABLE "Space" ALTER COLUMN "location" DROP DEFAULT;

ALTER TABLE "Booking" ALTER COLUMN "status" DROP DEFAULT;
ALTER TABLE "Booking" ALTER COLUMN "status" TYPE "BookingStatus" USING "status"::"BookingStatus";
ALTER TABLE "Booking" ALTER COLUMN "status" SET DEFAULT 'confirmed';
ALTER TABLE "Booking" ALTER COLUMN "totalPrice" TYPE DECIMAL(10,2) USING ROUND(trim("totalPrice")::numeric, 2);

ALTER TABLE "Membership" ALTER COLUMN "plan" DROP DEFAULT;
ALTER TABLE "Membership" ALTER COLUMN "plan" TYPE "Plan" USING "plan"::"Plan";
ALTER TABLE "Membership" ALTER COLUMN "plan" SET DEFAULT 'basic';

ALTER TABLE "Membership" DROP CONSTRAINT "Membership_userId_fkey";
ALTER TABLE "Membership" ADD CONSTRAINT "Membership_userId_fkey" FOREIGN KEY ("userId") REFERENCES "User"("id") ON DELETE CASCADE ON UPDATE CASCADE;

CREATE INDEX "Booking_spaceId_startTime_endTime_idx" ON "Booking"("spaceId", "startTime", "endTime");

DO $$
DECLARE
    r RECORD;
    other_id INTEGER;
BEGIN
    FOR r IN SELECT "id", "status" FROM "Booking" WHERE "status" <> 'canceled' AND "endTime" < "startTime" ORDER BY "id" LOOP
        UPDATE "Booking" SET "status" = 'canceled' WHERE "id" = r."id";
        INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
        VALUES ('Booking', r."id", 'status', r."status"::TEXT, 'canceled', 'end time before start time');
        RAISE NOTICE 'Booking % canceled: end time before start time', r."id";
    END LOOP;

    FOR r IN SELECT "id", "spaceId", "startTime", "endTime", "status" FROM "Booking" WHERE "status" <> 'canceled' ORDER BY "id" LOOP
        SELECT o."id" INTO other_id FROM "Booking" o
        WHERE o."spaceId" = r."spaceId"
        AND o."status" <> 'canceled'
        AND o."id" < r."id"
        AND o."startTime" < r."endTime"
        AND o."endTime" > r."startTime"
        ORDER BY o."id"
        LIMIT 1;

        IF other_id IS NOT NULL THEN
            UPDATE "Booking" SET "status" = 'canceled' WHERE "id" = r."id";
            INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
            VALUES ('Booking', r."id", 'status', r."status"::TEXT, 'canceled', 'overlaps booking ' || other_id);
            RAISE NOTICE 'Booking % canceled: overlaps booking %', r."id", other_id;
        END IF;
    END LOOP;
END $$;

ALTER TABLE "Booking" ADD CONSTRAINT "Booking_no_overlap"
EXCLUDE USING gist (
    "spaceId" WITH =,
    tsrange("startTime", "endTime") WITH &&
) WHERE ("status" <> 'canceled');
