-- osm2pgsql flex style for the bste places database.
-- Works with osm2pgsql 1.9+ and 2.x. Tables go to the schema given with --schema (places_new).
--
-- poi        one row per (object, type); an object can have several types (e.g. fuel + lpg)
-- settlement city / town / village / hamlet / suburb nodes, for the "near" field and "did you mean" (variants:
--            the other names of the place, see name_variants)
-- road       motorways and expressways (trunk + motorroad=yes) and their slip roads (link=true), with their road
--            numbers (ref, int_ref), name and tunnel flag; plus toll tunnels on other roads (extra=true, e.g. the
--            Felbertauerntunnel on the B108). Staging: post.sql keeps the numbered and named-tunnel stretches as
--            motorway_ref (the route's toll roads, 1 Dec) and drops the rest
--
-- Types and flags follow the places server's Overpass code (internal/geo in the private repo: PlaceFilters, stations.go),
-- so local and Overpass answers match.
-- services   highway=services / rest_area; staging only, dropped by post.sql
-- lift       ski lifts (aerialway lines); staging only: post.sql turns each into a ski_lift poi at
--            its start point, the bottom station (OSM draws lifts uphill)
-- ski_poly, country, lift_station
--            staging only, for the public ski-area file (ski.sql); import.sh drops them:
--            outlines of named ski areas, country borders, lift stations with a height (ele)

local tables = {}

tables.poi = osm2pgsql.define_table({
    name = 'poi',
    ids = { type = 'any', type_column = 'osm_type', id_column = 'osm_id' },
    columns = {
        { column = 'type', type = 'text', not_null = true },
        { column = 'name', type = 'text' },
        { column = 'tags', type = 'jsonb' },
        { column = 'geom', type = 'point', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.settlement = osm2pgsql.define_table({
    name = 'settlement',
    ids = { type = 'node', id_column = 'osm_id' },
    columns = {
        { column = 'name', type = 'text', not_null = true },
        { column = 'place', type = 'text', not_null = true },
        { column = 'population', type = 'int4' },
        -- Other names (name:de, name:it, alt_name, the parts of "Bruneck - Brunico", ...): a JSON array or NULL.
        { column = 'variants', type = 'jsonb' },
        { column = 'geom', type = 'point', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.road = osm2pgsql.define_table({
    name = 'road',
    ids = { type = 'way', id_column = 'osm_id' },
    columns = {
        { column = 'link', type = 'bool', not_null = true },
        { column = 'extra', type = 'bool', not_null = true }, -- a toll tunnel on another road: not for the fuel rule
        { column = 'ref', type = 'text' },
        { column = 'int_ref', type = 'text' },
        { column = 'name', type = 'text' },
        { column = 'tunnel', type = 'bool', not_null = true },
        { column = 'geom', type = 'linestring', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.services = osm2pgsql.define_table({
    name = 'services',
    ids = { type = 'any', type_column = 'osm_type', id_column = 'osm_id' },
    columns = {
        { column = 'geom', type = 'geometry', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.lift = osm2pgsql.define_table({
    name = 'lift',
    ids = { type = 'way', id_column = 'osm_id' },
    columns = {
        { column = 'name', type = 'text' },
        { column = 'tags', type = 'jsonb' },
        { column = 'geom', type = 'linestring', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.ski_poly = osm2pgsql.define_table({
    name = 'ski_poly',
    ids = { type = 'any', type_column = 'osm_type', id_column = 'osm_id' },
    columns = {
        { column = 'name', type = 'text', not_null = true },
        { column = 'geom', type = 'geometry', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.country = osm2pgsql.define_table({
    name = 'country',
    ids = { type = 'relation', id_column = 'osm_id' },
    columns = {
        { column = 'code', type = 'text', not_null = true }, -- ISO 3166-1 alpha-2
        { column = 'geom', type = 'geometry', projection = 4326, not_null = true },
    },
    indexes = {},
})

tables.lift_station = osm2pgsql.define_table({
    name = 'lift_station',
    ids = { type = 'any', type_column = 'osm_type', id_column = 'osm_id' },
    columns = {
        { column = 'ele', type = 'real', not_null = true }, -- metres above sea level, as tagged
        { column = 'geom', type = 'point', projection = 4326, not_null = true },
    },
    indexes = {},
})

-- Lifts that carry skiers up (keep in sync with liftTypes in internal/geo/overpass.go);
-- not zip lines, goods lifts or magic carpets.
local LIFT = {
    cable_car = true, gondola = true, mixed_lift = true, chair_lift = true, drag_lift = true,
    ['t-bar'] = true, ['j-bar'] = true, platter = true, rope_tow = true,
}

-- Lifts that don't run any more or aren't built yet, but are still mapped as aerialway=* (keep in sync with
-- ClosedLift in internal/geo/stations.go). Not used: construction=* (often the year a running lift was built)
-- and opening_hours or seasonal (a lift that is closed for the summer is still a lift).
local CLOSED_LIFT_KEYS = { 'disused', 'abandoned', 'demolished', 'removed', 'razed', 'ruins', 'proposed', 'planned' }

local function closed_lift(tags)
    for _, k in ipairs(CLOSED_LIFT_KEYS) do
        if tags[k] == 'yes' then return true end
    end
    return tags.operational_status == 'out_of_order' or tags.status == 'abandoned'
end

-- Keep in sync with reTruckOnly in internal/geo/stations.go:
--   \bAS ?24\b | tankpool ?24 | \bIDS\b | truck ?only | nur lkw
-- (Lua patterns; %f[...] is a word boundary.)
local TRUCK_PATTERNS = {
    '%f[%w]as ?24%f[%W]', 'tankpool ?24', '%f[%w]ids%f[%W]', 'truck ?only', 'nur lkw',
}

-- Same as the Overpass "near" lookup in internal/geo/placeinfo.go.
local SETTLEMENT = { city = true, town = true, village = true, hamlet = true, suburb = true }

-- The other names a place is searched by (the places server's "did you mean", for a name Nominatim didn't find):
-- the languages of the region and English, alt_name and the like (several separated by ';'), and the parts of a
-- bilingual name ("Bruneck - Brunico", "Bozen / Bolzano"). post.sql's name_variant table repeats this for ski areas.
local VARIANT_KEYS = { 'name:sl', 'name:de', 'name:it', 'name:en', 'name:fr', 'name:hu', 'name:hr', 'int_name',
    'alt_name', 'official_name', 'short_name', 'loc_name' }

local function name_variants(tags)
    local seen, out = { [tags.name] = true }, {}
    local function add(v)
        v = v and v:match('^%s*(.-)%s*$')
        if v and v ~= '' and not seen[v] then
            seen[v] = true
            out[#out + 1] = v
        end
    end
    for _, k in ipairs(VARIANT_KEYS) do
        if tags[k] then
            for part in tags[k]:gmatch('[^;]+') do add(part) end
        end
    end
    local bilingual = (tags.name:gsub(' / ', ' - '))
    if bilingual:find(' %- ') then
        for part in (bilingual .. ' - '):gmatch('(.-) %- ') do add(part) end
    end
    if #out == 0 then return nil end
    return out
end

local function add(list, value)
    for _, v in ipairs(list) do
        if v == value then return end
    end
    list[#list + 1] = value
end

-- Public toilets, and thermal baths / spas / saunas / hot springs (keep in sync with PlaceFilters and
-- SpaForGuestsOnly in internal/geo/overpass.go). A water park only when it is also a spa: spa=yes, sauna=yes or a
-- name that says so. Spas for a hotel's or club's guests only are left out (access=private/no: see insert_poi).
local SPA_NAMES = { 'term', 'therm', 'wellness', 'fürdő', 'toplice', 'banja' }
local SPA_GUESTS = { customers = true, permit = true, members = true, residents = true }

local function is_spa(tags)
    if SPA_GUESTS[tags.access] then return false end
    if tags.leisure == 'spa' or tags.leisure == 'sauna' or tags.amenity == 'public_bath'
        or tags.natural == 'hot_spring' then
        return true
    end
    if tags.leisure ~= 'water_park' then return false end
    if tags.spa == 'yes' or tags.sauna == 'yes' then return true end
    -- Only A-Z: lower() depends on the locale and can damage the bytes of accented letters.
    local name = (tags.name or ''):gsub('[A-Z]', string.lower)
    for _, w in ipairs(SPA_NAMES) do
        if name:find(w, 1, true) then return true end
    end
    return false
end

-- Rubbish points (keep in sync with PlaceFilters and ResidentsOnlyRubbish in internal/geo/overpass.go): waste points
-- and recycling containers, not street bins or recycling centres, and not those for residents only (access=private/no:
-- see insert_poi).
local function is_rubbish(tags)
    if tags.access == 'residents' then return false end
    return tags.amenity == 'waste_disposal' or (tags.amenity == 'recycling' and tags.recycling_type == 'container')
end

-- A motorhome stopover mapped only as a dump station, by its name (keep in sync with NamedStopover in
-- internal/geo/overpass.go). A lifecycle tag (disused:tourism …) wins over the name. Lower case is done for A-Z only:
-- string.lower depends on the locale and can break UTF-8.
local STOP_NAMES = { 'stellplatz', 'area sosta', 'sosta camper', 'area camper', 'aire de camping.?car',
    'postajališče za avtodome' }
local EMPTYING_NAMES = { 'entsorg', 'versorg', 'dump', 'scarico', 'vidange', 'service', 'station', 'borne', 'izpust',
    'praznj' }

local function is_named_stopover(tags)
    if tags.tourism then return false end
    local dump = tags.sanitary_dump_station
    if not (tags.amenity == 'sanitary_dump_station'
            or (tags.amenity == nil and (dump == 'yes' or dump == 'customers'))) then
        return false
    end
    for _, p in ipairs({ 'disused', 'abandoned', 'was', 'demolished', 'razed', 'removed' }) do
        if tags[p .. ':tourism'] or tags[p .. ':amenity'] then return false end
    end
    local name = (tags.name or ''):gsub('[A-Z]', string.lower)
    for _, w in ipairs(EMPTYING_NAMES) do
        if name:find(w) then return false end
    end
    for _, w in ipairs(STOP_NAMES) do
        if name:find(w) then return true end
    end
    return false
end

-- Food shops (keep in sync with PlaceFilters in internal/geo/overpass.go). Not the shop of a fuel station or campsite
-- mapped on the same object: that one is the station or the campsite.
local function is_supermarket(tags)
    if tags.amenity == 'fuel' or tags.tourism then return false end
    return tags.shop == 'supermarket' or tags.shop == 'convenience'
end

local function poi_types(tags)
    local t = {}
    if is_supermarket(tags) then add(t, 'supermarket') end
    if is_rubbish(tags) then add(t, 'rubbish') end
    if tags.amenity == 'toilets' then add(t, 'toilets') end
    if is_spa(tags) then add(t, 'spa') end
    if tags.tourism == 'camp_site' then add(t, 'campsite') end
    if tags.tourism == 'caravan_site' then
        -- Overpass returns caravan sites for both types
        add(t, 'campsite')
        add(t, 'motorhome_stop')
    end
    if tags.amenity == 'parking' and (tags.motorhome == 'designated' or tags.motorhome == 'yes') then
        add(t, 'motorhome_stop')
    end
    if tags.amenity == 'sanitary_dump_station'
        or tags.sanitary_dump_station == 'yes' or tags.sanitary_dump_station == 'customers' then
        add(t, 'dump_station')
    end
    if is_named_stopover(tags) then add(t, 'motorhome_stop') end
    if tags.amenity == 'drinking_water' or tags.amenity == 'water_point' then add(t, 'water') end
    -- Water for a motorhome tank also at dump stations, caravan sites, campsites
    -- and camper stops with drinking water (same as the Overpass filters).
    if tags.drinking_water == 'yes' or tags.water_point == 'yes' then
        if tags.amenity == 'sanitary_dump_station' or tags.tourism == 'caravan_site' or tags.tourism == 'camp_site'
            or (tags.amenity == 'parking' and (tags.motorhome == 'designated' or tags.motorhome == 'yes')) then
            add(t, 'water')
        end
    end
    if tags.landuse == 'winter_sports' then add(t, 'ski_area') end
    if tags.amenity == 'fuel' then
        add(t, 'fuel')
        if tags['fuel:lpg'] == 'yes' then add(t, 'lpg') end
    end
    return t
end

local function truck_only(tags)
    if tags.amenity ~= 'fuel' then return false end
    if tags.motorcar == 'no' then return true end
    local s = ' ' .. ((tags.brand or '') .. ' ' .. (tags.name or '') .. ' ' .. (tags.operator or '')):lower() .. ' '
    for _, p in ipairs(TRUCK_PATTERNS) do
        if s:find(p) then return true end
    end
    return false
end

local function insert_poi(object, types, geom)
    -- The public can't use private places (the MCP filters them too).
    if object.tags.access == 'private' or object.tags.access == 'no' then return end
    local tags = {}
    for k, v in pairs(object.tags) do tags[k] = v end
    if truck_only(tags) then tags['bste:truck_only'] = 'yes' end
    for _, t in ipairs(types) do
        tables.poi:insert({ type = t, name = object.tags.name, tags = tags, geom = geom })
    end
end

local function parse_population(value)
    if not value then return nil end
    local digits = value:gsub('[%s,%.]', '')
    local n = tonumber(digits)
    if n and n >= 0 and n < 2000000000 then return math.floor(n) end
    return nil
end

-- A height in metres as tagged in OSM ("1835", "1835.5", "1835 m"); anything else is ignored,
-- never guessed.
local function parse_ele(value)
    if not value then return nil end
    local s = (value:gsub(',', '.')):match('^%s*(%d+%.?%d*)%s*m?%s*$')
    local n = tonumber(s)
    if n and n > 0 and n < 5000 then return n end
    return nil
end

local function is_public(tags)
    return tags.access ~= 'private' and tags.access ~= 'no'
end

local function is_named_ski_area(tags)
    return tags.landuse == 'winter_sports' and tags.name and tags.name:match('%S') and is_public(tags)
end

local function is_services(tags)
    return tags.highway == 'services' or tags.highway == 'rest_area'
end

function osm2pgsql.process_node(object)
    local tags = object.tags
    local types = poi_types(tags)
    if #types > 0 then insert_poi(object, types, object:as_point()) end

    if SETTLEMENT[tags.place] and tags.name then
        tables.settlement:insert({
            name = tags.name,
            place = tags.place,
            population = parse_population(tags.population),
            variants = name_variants(tags),
            geom = object:as_point(),
        })
    end

    if is_services(tags) then tables.services:insert({ geom = object:as_point() }) end

    if tags.aerialway == 'station' then
        local ele = parse_ele(tags.ele)
        if ele then tables.lift_station:insert({ ele = ele, geom = object:as_point() }) end
    end
end

function osm2pgsql.process_way(object)
    local tags = object.tags
    local types = poi_types(tags)
    if #types > 0 then
        local geom
        if object.is_closed then
            geom = object:as_polygon():centroid()
        end
        if geom == nil or geom:is_null() then
            -- open way, or a closed way that is not a valid polygon
            geom = object:as_linestring():centroid()
        end
        insert_poi(object, types, geom)
    end

    if LIFT[tags.aerialway] and not closed_lift(tags) and tags.access ~= 'private' and tags.access ~= 'no' then
        local lt = {}
        for k, v in pairs(tags) do lt[k] = v end
        tables.lift:insert({ name = tags.name, tags = lt, geom = object:as_linestring() })
    end

    if object.is_closed then
        if is_named_ski_area(tags) then
            tables.ski_poly:insert({ name = tags.name, geom = object:as_polygon() })
        end
        if tags.aerialway == 'station' then
            local ele = parse_ele(tags.ele)
            if ele then tables.lift_station:insert({ ele = ele, geom = object:as_polygon():centroid() }) end
        end
    end

    local hw = tags.highway
    local tunnel = tags.tunnel ~= nil and tags.tunnel ~= 'no'
    local road = { ref = tags.ref, int_ref = tags.int_ref, name = tags.name, tunnel = tunnel, extra = false }
    if hw == 'motorway' or (hw == 'trunk' and tags.motorroad == 'yes') then
        road.link, road.geom = false, object:as_linestring()
        tables.road:insert(road)
    elseif hw == 'motorway_link' or (hw == 'trunk_link' and tags.motorroad == 'yes') then
        road.link, road.geom = true, object:as_linestring()
        tables.road:insert(road)
    elseif hw and tunnel and tags.toll == 'yes' then
        -- A toll tunnel on an ordinary road (Felbertauerntunnel, B108): named in the route's toll sections.
        road.link, road.extra, road.geom = false, true, object:as_linestring()
        tables.road:insert(road)
    end

    if is_services(tags) then
        if object.is_closed then
            tables.services:insert({ geom = object:as_polygon() })
        else
            tables.services:insert({ geom = object:as_linestring() })
        end
    end
end

function osm2pgsql.process_relation(object)
    local tags = object.tags
    if tags.type == 'boundary' then
        -- Country borders, to say which country a ski area is in. A border that is cut off at the
        -- edge of the extract cannot be built and is left out.
        local code = tags['ISO3166-1'] or tags['ISO3166-1:alpha2']
        if tags.boundary == 'administrative' and tags.admin_level == '2' and code and code:match('^%a%a$') then
            tables.country:insert({ code = code:upper(), geom = object:as_multipolygon() })
        end
        return
    end
    if tags.type ~= 'multipolygon' then return end
    local types = poi_types(tags)
    if #types > 0 then insert_poi(object, types, object:as_multipolygon():centroid()) end
    if is_named_ski_area(tags) then
        tables.ski_poly:insert({ name = tags.name, geom = object:as_multipolygon() })
    end
    if is_services(tags) then tables.services:insert({ geom = object:as_multipolygon() }) end
end
