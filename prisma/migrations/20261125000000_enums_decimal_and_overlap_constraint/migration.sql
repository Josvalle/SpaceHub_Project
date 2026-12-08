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
    SELECT translate(lower(regexp_replace(trim(coalesce(value, '')), '[\s-]+', '_', 'g')), 'áéíóúñ', 'aeioun')
$$ LANGUAGE SQL IMMUTABLE;

WITH mapped AS (
    SELECT "id", "role" AS old_value,
        CASE
            WHEN "normalize_key"("role") IN ('admin', 'administrator', 'administrador') THEN 'admin'
            WHEN "normalize_key"("role") IN ('member', 'miembro', 'user', 'usuario') THEN 'member'
        END AS value
    FROM "User"
), changed AS (
    UPDATE "User" u SET "role" = coalesce(m.value, 'member')
    FROM mapped m
    WHERE u."id" = m."id" AND u."role" IS DISTINCT FROM coalesce(m.value, 'member')
    RETURNING u."id", m.old_value, u."role" AS new_value, m.value IS NULL AS guessed
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'User', "id", 'role', old_value, new_value,
    CASE WHEN guessed THEN 'unknown value, default assigned: review manually' ELSE 'normalized to enum' END
FROM changed;

WITH mapped AS (
    SELECT "id", "type" AS old_value,
        CASE
            WHEN "normalize_key"("type") IN ('desk', 'escritorio', 'hot_desk', 'hotdesk', 'coworking') THEN 'desk'
            WHEN "normalize_key"("type") IN ('private_room', 'privateroom', 'room', 'sala', 'sala_privada', 'oficina', 'meeting_room', 'sala_de_reuniones') THEN 'private_room'
            WHEN "normalize_key"("type") IN ('suite', 'suite_privada', 'oficina_privada') THEN 'suite'
        END AS value
    FROM "Space"
), changed AS (
    UPDATE "Space" s SET "type" = coalesce(m.value, 'desk')
    FROM mapped m
    WHERE s."id" = m."id" AND s."type" IS DISTINCT FROM coalesce(m.value, 'desk')
    RETURNING s."id", m.old_value, s."type" AS new_value, m.value IS NULL AS guessed
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Space', "id", 'type', old_value, new_value,
    CASE WHEN guessed THEN 'unknown value, default assigned: review manually' ELSE 'normalized to enum' END
FROM changed;

WITH mapped AS (
    SELECT "id", "status" AS old_value,
        CASE
            WHEN "normalize_key"("status") IN ('pending', 'pendiente') THEN 'pending'
            WHEN "normalize_key"("status") IN ('confirmed', 'confirmado', 'confirmada', 'active', 'activa', 'booked') THEN 'confirmed'
            WHEN "normalize_key"("status") IN ('canceled', 'cancelled', 'cancelado', 'cancelada') THEN 'canceled'
        END AS value
    FROM "Booking"
), changed AS (
    UPDATE "Booking" b SET "status" = coalesce(m.value, 'pending')
    FROM mapped m
    WHERE b."id" = m."id" AND b."status" IS DISTINCT FROM coalesce(m.value, 'pending')
    RETURNING b."id", m.old_value, b."status" AS new_value, m.value IS NULL AS guessed
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Booking', "id", 'status', old_value, new_value,
    CASE WHEN guessed THEN 'unknown value, default assigned: review manually' ELSE 'normalized to enum' END
FROM changed;

WITH mapped AS (
    SELECT "id", "plan" AS old_value,
        CASE
            WHEN "normalize_key"("plan") IN ('basic', 'basico') THEN 'basic'
            WHEN "normalize_key"("plan") IN ('pro', 'premium') THEN 'pro'
            WHEN "normalize_key"("plan") IN ('enterprise', 'empresa', 'empresarial', 'business') THEN 'enterprise'
        END AS value
    FROM "Membership"
), changed AS (
    UPDATE "Membership" mb SET "plan" = coalesce(m.value, 'basic')
    FROM mapped m
    WHERE mb."id" = m."id" AND mb."plan" IS DISTINCT FROM coalesce(m.value, 'basic')
    RETURNING mb."id", m.old_value, mb."plan" AS new_value, m.value IS NULL AS guessed
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Membership', "id", 'plan', old_value, new_value,
    CASE WHEN guessed THEN 'unknown value, default assigned: review manually' ELSE 'normalized to enum' END
FROM changed;

DROP FUNCTION "normalize_key"(TEXT);

WITH inverted AS (
    SELECT "id", "status" AS old_value FROM "Booking"
    WHERE "status" <> 'canceled' AND "endTime" < "startTime"
), changed AS (
    UPDATE "Booking" b SET "status" = 'canceled'
    FROM inverted i
    WHERE b."id" = i."id"
    RETURNING b."id", i.old_value
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Booking', "id", 'status', old_value, 'canceled', 'end time before start time' FROM changed;

WITH prices AS (
    SELECT b."id", b."totalPrice" AS old_value,
        b."endTime" < b."startTime" AS inverted,
        CASE WHEN trim(b."totalPrice") ~ '^-?[0-9]+(\.[0-9]+)?$' THEN trim(b."totalPrice")::numeric END AS stored,
        ROUND(s."pricePerHour" * EXTRACT(EPOCH FROM (b."endTime" - b."startTime")) / 3600, 2) AS expected
    FROM "Booking" b
    JOIN "Space" s ON s."id" = b."spaceId"
), fixed AS (
    SELECT "id", old_value, inverted,
        CASE WHEN inverted THEN 0.00 ELSE expected END AS new_value,
        CASE
            WHEN stored IS NULL THEN 'price is not a number'
            WHEN stored < 0 THEN 'negative price'
            WHEN stored >= 100000000 THEN 'price too large'
            WHEN NOT inverted AND ROUND(stored, 2) <> expected THEN 'price does not match pricePerHour x duration'
        END AS problem
    FROM prices
), changed AS (
    UPDATE "Booking" b SET "totalPrice" = f.new_value::TEXT
    FROM fixed f
    WHERE b."id" = f."id" AND f.problem IS NOT NULL
    RETURNING b."id", f.old_value, b."totalPrice" AS new_value, f.problem, f.inverted
)
INSERT INTO "MigrationLog" ("tableName", "recordId", "field", "oldValue", "newValue", "reason")
SELECT 'Booking', "id", 'totalPrice', old_value, new_value,
    problem || CASE WHEN inverted THEN ', set to 0 on canceled booking with inverted times' ELSE ', recalculated' END
FROM changed;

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
