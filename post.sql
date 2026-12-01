-- Runs after osm2pgsql has filled places_new. Needs: psql -v osm_ts='<ISO timestamp>'
\set ON_ERROR_STOP on
SET search_path = places_new, public;

-- 1. Geography columns and indexes (osm2pgsql writes geometry, the MCP queries geography)
ALTER TABLE poi        ALTER COLUMN geom TYPE geography(Point, 4326) USING geom::geography;
ALTER TABLE settlement ALTER COLUMN geom TYPE geography(Point, 4326) USING geom::geography;
ALTER TABLE road       ALTER COLUMN geom TYPE geography USING geom::geography;
ALTER TABLE services   ALTER COLUMN geom TYPE geography USING geom::geography;
ALTER TABLE coverage   ALTER COLUMN geom TYPE geography(Geometry, 4326);

-- Ski lifts: one ski_lift place per lift at its bottom station (the line's start point;
-- OSM draws lifts uphill). The top station (the line's end point) goes into the tags as
-- top_lat/top_lon: the places server finds the highest point of a ski area from it.
-- The lift table is staging only.
INSERT INTO poi (osm_type, osm_id, type, name, tags, geom)
SELECT 'W', osm_id, 'ski_lift', name,
       coalesce(tags, '{}'::jsonb) || jsonb_build_object(
           'top_lat', round(ST_Y(ST_EndPoint(geom))::numeric, 5)::text,
           'top_lon', round(ST_X(ST_EndPoint(geom))::numeric, 5)::text),
       ST_StartPoint(geom)::geography
  FROM lift;
DROP TABLE lift;

-- Same object listed twice (overlapping extracts) -> keep one row
DELETE FROM poi a USING poi b
 WHERE a.ctid < b.ctid AND a.osm_type = b.osm_type AND a.osm_id = b.osm_id AND a.type = b.type;
DELETE FROM settlement a USING settlement b
 WHERE a.ctid < b.ctid AND a.osm_id = b.osm_id;

ALTER TABLE poi ADD PRIMARY KEY (osm_type, osm_id, type);
CREATE INDEX poi_geom_idx ON poi USING gist (geom);
CREATE INDEX poi_type_idx ON poi (type);
CREATE INDEX settlement_geom_idx ON settlement USING gist (geom);
-- Settlement names by their first letters (any case), for the places server's "did you mean" when a place name
-- is not found: lower(name) LIKE 'ara%'.
CREATE INDEX settlement_name_prefix_idx ON settlement (lower(name) text_pattern_ops);
CREATE INDEX road_geom_idx ON road USING gist (geom);
CREATE INDEX services_geom_idx ON services USING gist (geom);
ANALYZE road; ANALYZE services;

-- 2. Fuel stations on motorways / expressways (same rules as the Overpass code):
--    within 100 m of a services/rest area that itself lies within 250 m of a
--    motorway/expressway or its slip road (some city stations are wrongly mapped
--    as highway=services), or within 30 m of a carriageway.
DELETE FROM services s
 WHERE NOT EXISTS (SELECT 1 FROM road r WHERE NOT r.extra AND ST_DWithin(r.geom, s.geom, 250));
UPDATE poi p
   SET tags = p.tags || '{"bste:motorway": "yes"}'
 WHERE p.type IN ('fuel', 'lpg')
   AND (EXISTS (SELECT 1 FROM services s WHERE ST_DWithin(s.geom, p.geom, 100))
     OR EXISTS (SELECT 1 FROM road r WHERE NOT r.link AND NOT r.extra AND ST_DWithin(r.geom, p.geom, 30)));

-- 3. Road numbers for the route's toll sections (the places server's route tool, 1 Dec): the carriageways (no slip
--    roads) that have a number or are a named tunnel, simplified to about 10 m. The server finds the numbers along
--    a route's toll stretches here (openrouteservice gives none), and a toll tunnel by its name.
CREATE TABLE motorway_ref AS
SELECT nullif(trim(ref), '')     AS ref,
       nullif(trim(int_ref), '') AS int_ref,
       CASE WHEN tunnel THEN nullif(trim(name), '') END AS tunnel_name,
       ST_Simplify(geom::geometry, 0.0001)::geography AS geom
  FROM road
 WHERE NOT link
   AND (nullif(trim(ref), '') IS NOT NULL OR nullif(trim(int_ref), '') IS NOT NULL
        OR (tunnel AND nullif(trim(name), '') IS NOT NULL));
CREATE INDEX motorway_ref_geom_idx ON motorway_ref USING gist (geom);
ANALYZE motorway_ref;

DROP TABLE road;
DROP TABLE services;

-- 2b. Every name a place or ski area is searched by, for the places server's "did you mean" (geocode found nothing:
--     "Brunica" -> Brunico, "Krobplatz" -> Kronplatz): the name itself, its variants (places.lua name_variants) and,
--     for ski areas, name:xx / alt_name and the parts of a bilingual name. Searched by its first letters.
CREATE TABLE name_variant AS
SELECT DISTINCT v.variant, s.name, s.place AS kind, s.population, s.geom
  FROM settlement s,
       LATERAL (SELECT s.name AS variant
                UNION SELECT jsonb_array_elements_text(coalesce(s.variants, '[]'::jsonb))) v
 WHERE s.place IN ('city', 'town', 'village')
UNION
SELECT DISTINCT trim(v.variant), p.name, 'ski_area', NULL::int, p.geom
  FROM poi p,
       LATERAL (SELECT p.name AS variant
                UNION SELECT regexp_split_to_table(p.name, ' [-/] ')
                UNION SELECT p.tags->>k FROM unnest(ARRAY['name:sl', 'name:de', 'name:it', 'name:en', 'name:fr']) k
                UNION SELECT unnest(string_to_array(p.tags->>'alt_name', ';'))) v
 WHERE p.type = 'ski_area' AND p.name IS NOT NULL AND v.variant IS NOT NULL AND trim(v.variant) <> '';
CREATE INDEX name_variant_prefix_idx ON name_variant (lower(variant) text_pattern_ops);

-- 3. Coverage: one unioned row for the MCP's Covers() check
INSERT INTO coverage (country, geom)
SELECT 'ALL', ST_Union(geom::geometry)::geography FROM coverage;

-- 4. Meta
CREATE TABLE meta (imported_at timestamptz NOT NULL, osm_timestamp timestamptz NOT NULL);
INSERT INTO meta VALUES (now(), :'osm_ts');

ANALYZE poi; ANALYZE settlement; ANALYZE name_variant; ANALYZE coverage;

-- Sanity check and swap: swap.sql (also used when restoring a dump built by CI).
