import Blosc
import HTTP
using Dates: Date, DateTime, Hour, Second, now
using NCDatasets: NCDataset, defDim, defVar

# ─── OAuth2 token ─────────────────────────────────────────────────────────────

const AUTH_URL = "https://auth.marine.copernicus.eu/realms/MIS/protocol/openid-connect/token"

mutable struct ZarrTokenCache
    token      :: String
    expires_at :: DateTime
end

const TOKEN_CACHE = Ref{Union{Nothing, ZarrTokenCache}}(nothing)

function get_token(username::String, password::String)
    cache = TOKEN_CACHE[]
    !isnothing(cache) && now() < cache.expires_at - Second(60) && return cache.token

    body = "client_id=toolbox&grant_type=password" *
           "&username=$(HTTP.URIs.escapeuri(username))" *
           "&password=$(HTTP.URIs.escapeuri(password))" *
           "&scope=openid+profile+email"
    resp = HTTP.post(AUTH_URL,
                     ["Content-Type" => "application/x-www-form-urlencoded"],
                     body; status_exception=true, readtimeout=30)
    data = JSON3.read(resp.body)
    token = String(data["access_token"])
    expires_in = haskey(data, "expires_in") ? Int(data["expires_in"]) : 600
    TOKEN_CACHE[] = ZarrTokenCache(token, now() + Second(Int(expires_in)))
    return token
end

# ─── Known Zarr URLs (avoids STAC traversal on every call) ────────────────────
# URLs point to versioned stores on CloudFerro S3. They may go stale when CMEMS
# releases a new version; if so, remove the stale entries and discover_zarr_url()
# will find the current URLs via the STAC catalogue.
#
# Each dataset comes in two layouts of the same data. geoChunked chunks hold a long
# time series of a small tile (GLORYS: 2081 days × 1 depth × 16 × 16), so they suit
# long series over small regions; timeChunked chunks hold one time step of a large
# area (GLORYS: 1 day × 1 depth × 512 × 2048), so they suit short periods over large
# regions. subset_via_zarr reads from the one that needs fewer bytes. Both have all
# depth levels: timeChunked as `elevation` (negative, deepest first), geoChunked as
# `depth`; subset_via_zarr writes positive depth, shallowest first, either way.

const KNOWN_ZARR_URLS = Dict{String,String}(
    # Physics 0.083° (bucket mdl-arco-geo-025)
    "cmems_mod_glo_phy_my_0.083deg_P1D-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-geo-025/arco/" *
        "GLOBAL_MULTIYEAR_PHY_001_030/" *
        "cmems_mod_glo_phy_my_0.083deg_P1D-m_202311/geoChunked.zarr",
    "cmems_mod_glo_phy_my_0.083deg_P1M-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-geo-025/arco/" *
        "GLOBAL_MULTIYEAR_PHY_001_030/" *
        "cmems_mod_glo_phy_my_0.083deg_P1M-m_202311/geoChunked.zarr",
    # BGC 0.25° (bucket mdl-arco-geo-018; variables: chl, no3, nppv, o2, po4, si)
    "cmems_mod_glo_bgc_my_0.25deg_P1D-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-geo-018/arco/" *
        "GLOBAL_MULTIYEAR_BGC_001_029/" *
        "cmems_mod_glo_bgc_my_0.25deg_P1D-m_202406/geoChunked.zarr",
    "cmems_mod_glo_bgc_my_0.25deg_P1M-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-geo-018/arco/" *
        "GLOBAL_MULTIYEAR_BGC_001_029/" *
        "cmems_mod_glo_bgc_my_0.25deg_P1M-m_202406/geoChunked.zarr",
)

const KNOWN_TIME_CHUNKED_ZARR_URLS = Dict{String,String}(
    "cmems_mod_glo_phy_my_0.083deg_P1D-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-time-025/arco/" *
        "GLOBAL_MULTIYEAR_PHY_001_030/" *
        "cmems_mod_glo_phy_my_0.083deg_P1D-m_202311/timeChunked.zarr",
    "cmems_mod_glo_phy_my_0.083deg_P1M-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-time-025/arco/" *
        "GLOBAL_MULTIYEAR_PHY_001_030/" *
        "cmems_mod_glo_phy_my_0.083deg_P1M-m_202311/timeChunked.zarr",
    "cmems_mod_glo_bgc_my_0.25deg_P1D-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-time-018/arco/" *
        "GLOBAL_MULTIYEAR_BGC_001_029/" *
        "cmems_mod_glo_bgc_my_0.25deg_P1D-m_202406/timeChunked.zarr",
    "cmems_mod_glo_bgc_my_0.25deg_P1M-m" =>
        "https://s3.waw3-1.cloudferro.com/mdl-arco-time-018/arco/" *
        "GLOBAL_MULTIYEAR_BGC_001_029/" *
        "cmems_mod_glo_bgc_my_0.25deg_P1M-m_202406/timeChunked.zarr",
)

# ─── STAC discovery (used when dataset not in KNOWN_ZARR_URLS) ────────────────

const CONFIG_URL = "https://stac.marine.copernicus.eu/clients-config-v1"

holds_variables(url, variables) =
    all(v -> haskey(load_zmeta(url)["metadata"], v * "/.zarray"), variables)

function discover_zarr_url(dataset_id::String, variables=String[])
    config      = JSON3.read(HTTP.get(CONFIG_URL; status_exception=true, readtimeout=30).body)
    stac_root   = String(config["catalogues"][1]["stacRoot"])
    mapping_url = String(config["catalogues"][1]["idMapping"])

    mapping = JSON3.read(HTTP.get(mapping_url; status_exception=true, readtimeout=60).body)
    haskey(mapping, dataset_id) || error("Dataset '$dataset_id' not found in CMEMS catalogue")
    product_ids = String.(split(String(mapping[dataset_id]), ","))

    for product_id in product_ids
        product_resp = HTTP.get(joinpath(stac_root, product_id, "product.stac.json");
                                status_exception=false, readtimeout=30)
        product_resp.status >= 300 && continue
        product = JSON3.read(product_resp.body)

        for link in product["links"]
            haskey(link, "rel") && link["rel"] == "item" || continue
            href = String(link["href"])
            contains(href, dataset_id) || continue

            dataset_resp = HTTP.get(joinpath(stac_root, product_id, href);
                                    status_exception=false, readtimeout=30)
            dataset_resp.status >= 300 && continue
            dataset = JSON3.read(dataset_resp.body)

            geo_url, time_url, static_url = nothing, nothing, nothing
            for (_, asset) in pairs(dataset["assets"])
                asset_href = haskey(asset, "href") ? String(asset["href"]) : ""
                contains(asset_href, "geoChunked")  && (geo_url    = String(asset_href))
                contains(asset_href, "timeChunked") && (time_url   = String(asset_href))
                endswith(asset_href, "static.zarr") && (static_url = String(asset_href))
            end
            # Both layouts hold the same data; subset_via_zarr reads from the one needing fewer bytes
            stores = String[u for u in (geo_url, time_url) if !isnothing(u)]
            isempty(stores) || return stores
            # Static datasets are split into parts (coords, bathy, mdt), each with its own store
            !isnothing(static_url) && holds_variables(static_url, variables) && return [static_url]
        end
    end
    error("No geoChunked, timeChunked or static Zarr holding $variables found for '$dataset_id'")
end

# The stores holding `dataset_id`, geoChunked first: for time-varying datasets both layouts
# of the same data (subset_via_zarr reads from the cheaper one), for static ones a single store.
function zarr_urls(dataset_id::String, variables=String[])
    haskey(KNOWN_ZARR_URLS, dataset_id) &&
        return [KNOWN_ZARR_URLS[dataset_id], KNOWN_TIME_CHUNKED_ZARR_URLS[dataset_id]]
    return discover_zarr_url(dataset_id, variables)
end

zarr_url(dataset_id::String, variables=String[]) = first(zarr_urls(dataset_id, variables))

# ─── Zarr metadata ─────────────────────────────────────────────────────────────

struct ZarrArrayMeta{C, F, S, O}
    shape         :: NTuple{4, Int}
    ndim          :: Int
    chunks        :: NTuple{4, Int}
    dtype         :: String
    compressor_id :: C
    fill_value    :: F
    scale_factor  :: S
    add_offset    :: O
end

function load_zmeta(url::String)
    resp = HTTP.get(url * "/.zmetadata"; status_exception=true, readtimeout=30)
    return JSON3.read(resp.body)
end

function parse_array_meta(zmeta, varpath::String)::ZarrArrayMeta
    zarray    = zmeta["metadata"][varpath * "/.zarray"]
    Ndims     = length(zarray["shape"])
    shape_vec = Int[zarray["shape"]...]
    chunk_vec = Int[zarray["chunks"]...]

    while length(shape_vec) < 4; pushfirst!(shape_vec, 1); end
    while length(chunk_vec) < 4; pushfirst!(chunk_vec, 1); end

    compressor_id = let c = zarray["compressor"]
        (isnothing(c) || !haskey(c, "id")) ? nothing : String(c["id"])
    end
    fill_value = let f = zarray["fill_value"]
        if isnothing(f)
            nothing
        elseif f isa AbstractString
            parse(Float64, String(f))
        else
            Float64(f)
        end
    end

    scale_factor, add_offset = nothing, nothing
    attrs_key = varpath * "/.zattrs"
    if haskey(zmeta["metadata"], attrs_key)
        attrs = zmeta["metadata"][attrs_key]
        haskey(attrs, "scale_factor") && (scale_factor = Float64(attrs["scale_factor"]))
        haskey(attrs, "add_offset")   && (add_offset   = Float64(attrs["add_offset"]))
    end

    return ZarrArrayMeta(
        ntuple(i -> shape_vec[i], 4),
        Ndims,
        ntuple(i -> chunk_vec[i], 4),
        String(zarray["dtype"]),
        compressor_id, fill_value, scale_factor, add_offset,
    )
end

# ─── Chunk fetch & decode ──────────────────────────────────────────────────────

function fetch_raw(url::String, key::String, token::Union{String,Nothing})
    headers = isnothing(token) ? Pair{String,String}[] : ["Authorization" => "Bearer $token"]
    for attempt in 1:5
        resp = HTTP.get(url * "/" * key, headers;
                        status_exception=false, readtimeout=120, retry=false)
        # S3 endpoints reject Bearer tokens with 400; retry without auth
        if resp.status == 400 && !isempty(headers)
            headers = Pair{String,String}[]
            resp = HTTP.get(url * "/" * key, headers;
                            status_exception=false, readtimeout=120, retry=false)
        end
        (resp.status == 404 || resp.status == 403) && return nothing
        resp.status < 300 && return resp.body
        retryable = resp.status >= 500 || resp.status == 408 || resp.status == 429
        retryable || error("HTTP $(resp.status) for $key")
        attempt < 5 && sleep(10 * attempt)
        attempt == 5 && error("HTTP $(resp.status) for $key after 5 attempts")
    end
end

function decode_chunk(raw::Vector{UInt8}, meta::ZarrArrayMeta)::Vector{Float32}
    buffer = if meta.compressor_id == "blosc"
        Blosc.decompress(UInt8, raw)
    else
        raw
    end

    vals = if meta.dtype in ("<i2", ">i2")
        Float32.(reinterpret(Int16, buffer))
    elseif meta.dtype in ("<i4", ">i4")
        Float32.(reinterpret(Int32, buffer))
    elseif meta.dtype in ("<f4", ">f4")
        reinterpret(Float32, buffer)
    elseif meta.dtype in ("<f8", ">f8")
        Float32.(reinterpret(Float64, buffer))
    else
        error("Unsupported dtype $(meta.dtype)")
    end

    scale    = isnothing(meta.scale_factor) ? 1.0f0 : Float32(meta.scale_factor)
    offset   = isnothing(meta.add_offset)   ? 0.0f0 : Float32(meta.add_offset)
    fill_val = isnothing(meta.fill_value)   ? nothing : Float32(meta.fill_value)

    out = similar(vals)
    fill_is_nan = !isnothing(fill_val) && isnan(Float32(fill_val))
    @inbounds for i in eachindex(vals)
        v = vals[i]
        is_fill = if isnothing(fill_val)
            false
        elseif fill_is_nan
            isnan(v)
        else
            v == Float32(fill_val)
        end
        out[i] = is_fill ? NaN32 : v * scale + offset
    end
    return out
end

# ─── 1-D coordinate loading ────────────────────────────────────────────────────

function load_coordinate(url, zmeta, varpath, token)
    meta       = parse_array_meta(zmeta, varpath)
    Nelements  = meta.shape[4]
    chunk_size = meta.chunks[4]
    Nchunks    = cld(Nelements, chunk_size)

    result = Vector{Float64}(undef, Nelements)
    for chunk_index in 0:(Nchunks - 1)
        key   = "$varpath/$chunk_index"
        start = chunk_index * chunk_size
        len   = min(chunk_size, Nelements - start)
        raw   = fetch_raw(url, key, token)
        isnothing(raw) && continue
        vals  = decode_chunk(raw, meta)
        result[(start + 1):(start + len)] .= Float64.(vals[1:len])
    end
    return result
end

# ─── Index helpers ─────────────────────────────────────────────────────────────

# Indices of the ascending `coords` selected for [lo, hi], following the toolbox's
# `coordinates_selection_method`: points within the bounds ("inside"), the smallest
# range enclosing them ("outside"), or the points nearest to each bound ("nearest").
coordinate_range(coords, lo, hi, method::String) = coordinate_range(coords, Float64(lo), Float64(hi), Val(Symbol(method)))

coordinate_range(coords, lo, hi, ::Val{:inside}) =
    searchsortedfirst(coords, lo) : searchsortedlast(coords, hi)

coordinate_range(coords, lo, hi, ::Val{:outside}) =
    max(1, searchsortedlast(coords, lo)) : min(length(coords), searchsortedfirst(coords, hi))

coordinate_range(coords, lo, hi, ::Val{:nearest}) =
    nearest_index(coords, lo) : nearest_index(coords, hi)

coordinate_range(coords, lo, hi, ::Val{method}) where method =
    throw(ArgumentError("coordinates_selection_method = \"$method\" is not supported by the Zarr backend; " *
                        "use \"inside\", \"outside\" or \"nearest\""))

nearest_index(coords, x) = argmin(abs.(coords .- clamp(x, first(coords), last(coords))))

function depth_range(depths, minimum_depth, maximum_depth, method)
    isnothing(minimum_depth) && isnothing(maximum_depth) && return 1:length(depths)
    lo = isnothing(minimum_depth) ? -Inf : Float64(minimum_depth)
    hi = isnothing(maximum_depth) ?  Inf : Float64(maximum_depth)
    # Elevation convention (negative, e.g. -5727 … -0.49): invert lo/hi
    return if !isempty(depths) && depths[end] < 0
        coordinate_range(depths, -hi, -lo, method)
    else
        coordinate_range(depths, lo, hi, method)
    end
end

const EPOCH = DateTime(1950, 1, 1)

function time_range(time_values::Vector{Float64}, t0::DateTime, t1::DateTime)
    date_start, date_stop = Date(t0), Date(t1)
    indices = Int[]
    for (i, hours) in enumerate(time_values)
        dt = EPOCH + Hour(round(Int, hours))
        Date(dt) >= date_start && Date(dt) <= date_stop && push!(indices, i - 1)
    end
    return indices
end

# ─── 4-D chunk download (time, depth, latitude, longitude) ────────────────────

struct ChunkJob4D
    key        :: String
    slab       :: Int
    src_lon    :: UnitRange{Int}
    src_lat    :: UnitRange{Int}
    dst_lon    :: UnitRange{Int}
    dst_lat    :: UnitRange{Int}
    id         :: Int
    it         :: Int
end

struct ChunkJob3D
    key        :: String
    slab       :: Int
    src_lon    :: UnitRange{Int}
    src_lat    :: UnitRange{Int}
    dst_lon    :: UnitRange{Int}
    dst_lat    :: UnitRange{Int}
    it         :: Int
end

# Zarr v2 stores every chunk full-size in C order; `slab` is the 0-based (lat × lon) plane within it.
function chunk_tile(raw::Vector{UInt8}, meta::ZarrArrayMeta, slab, chunk_lat, chunk_lon)
    values = decode_chunk(raw, meta)
    Nplane = chunk_lat * chunk_lon
    # Zarr C-order (lat × lon) → Julia column-major (lon × lat)
    return reshape(values[(slab * Nplane + 1):((slab + 1) * Nplane)], chunk_lon, chunk_lat)
end

function overlap_ranges(chunk_start, chunk_size, global_start, global_stop, total)
    actual  = min(chunk_size, total - chunk_start * chunk_size)
    c_start = chunk_start * chunk_size + 1
    c_stop  = c_start + actual - 1
    o_start = max(global_start, c_start)
    o_stop  = min(global_stop,  c_stop)
    o_start > o_stop && return nothing, nothing, nothing
    src = (o_start - c_start + 1):(o_stop - c_start + 1)
    dst = (o_start - global_start + 1):(o_stop - global_start + 1)
    return actual, src, dst
end

# Returns (Nx, Ny, Ndepth, Ntime) for NCDatasets column-major layout.
function fetch_4d(url::String, meta::ZarrArrayMeta, varname::String,
                  time_indices::Vector{Int},
                  depth_indices::AbstractRange{Int},
                  latitude_indices::AbstractRange{Int},
                  longitude_indices::AbstractRange{Int},
                  token::Union{String, Nothing})
    chunk_time, chunk_depth, chunk_lat, chunk_lon = meta.chunks
    _, Ndepth_total, Ny_total, Nx_total = meta.shape

    Ntime  = length(time_indices)
    Ndepth = length(depth_indices)
    Ny     = length(latitude_indices)
    Nx     = length(longitude_indices)
    out    = fill(NaN32, Nx, Ny, Ndepth, Ntime)

    lat_start = first(latitude_indices);  lat_stop = last(latitude_indices)
    lon_start = first(longitude_indices); lon_stop = last(longitude_indices)
    lat_chunk_start = div(lat_start - 1, chunk_lat)
    lat_chunk_stop  = div(lat_stop  - 1, chunk_lat)
    lon_chunk_start = div(lon_start - 1, chunk_lon)
    lon_chunk_stop  = div(lon_stop  - 1, chunk_lon)

    jobs = ChunkJob4D[]
    for (it, ti) in enumerate(time_indices), (id, di) in enumerate(depth_indices),
        lat_chunk in lat_chunk_start:lat_chunk_stop,
        lon_chunk in lon_chunk_start:lon_chunk_stop

        act_lat, src_lat, dst_lat = overlap_ranges(lat_chunk, chunk_lat,
                                                   lat_start, lat_stop, Ny_total)
        isnothing(act_lat) && continue
        act_lon, src_lon, dst_lon = overlap_ranges(lon_chunk, chunk_lon,
                                                   lon_start, lon_stop, Nx_total)
        isnothing(act_lon) && continue

        t_chunk = div(ti, chunk_time)
        d_chunk = div(di - 1, chunk_depth)
        slab = mod(ti, chunk_time) * chunk_depth + mod(di - 1, chunk_depth)
        key = "$varname/$t_chunk.$d_chunk.$lat_chunk.$lon_chunk"
        push!(jobs, ChunkJob4D(key, slab, src_lon, src_lat,
                               dst_lon, dst_lat, id, it))
    end

    @info "  $varname: fetching $(length(jobs)) chunks ($(min(32, length(jobs))) concurrent)..."
    results = asyncmap(jobs; ntasks=min(32, length(jobs))) do job
        raw = fetch_raw(url, job.key, token)
        isnothing(raw) && return nothing
        tile = chunk_tile(raw, meta, job.slab, chunk_lat, chunk_lon)
        (slice   = tile[job.src_lon, job.src_lat],
         dst_lon = job.dst_lon, dst_lat = job.dst_lat,
         id      = job.id,      it      = job.it)
    end

    for r in results
        isnothing(r) && continue
        out[r.dst_lon, r.dst_lat, r.id, r.it] .= r.slice
    end
    return out
end

# Chunk keys of (time, lat, lon) variables carry the time chunk; static (lat, lon) ones do not.
plane_chunk_key(varname, ndim, t_chunk, lat_chunk, lon_chunk) =
    ndim == 3 ? "$varname/$t_chunk.$lat_chunk.$lon_chunk" : "$varname/$lat_chunk.$lon_chunk"

# Returns (Nx, Ny, Ntime) for 3-D variables like zos, and (Nx, Ny, 1) for 2-D ones like deptho.
function fetch_3d(url::String, meta::ZarrArrayMeta, varname::String,
                  time_indices::Vector{Int},
                  latitude_indices::AbstractRange{Int},
                  longitude_indices::AbstractRange{Int},
                  token::Union{String, Nothing})
    @assert meta.ndim in (2, 3) "Expected 2-D or 3-D variable, got ndim=$(meta.ndim)"

    # parse_array_meta left-pads to 4 dims; real dims at indices 2:4
    Ntime_total, Ny_total, Nx_total = meta.shape[2], meta.shape[3], meta.shape[4]
    chunk_time, chunk_lat, chunk_lon    = meta.chunks[2], meta.chunks[3], meta.chunks[4]

    Ntime = length(time_indices)
    Ny    = length(latitude_indices)
    Nx    = length(longitude_indices)
    out   = fill(NaN32, Nx, Ny, Ntime)

    lat_start = first(latitude_indices);  lat_stop = last(latitude_indices)
    lon_start = first(longitude_indices); lon_stop = last(longitude_indices)
    lat_chunk_start = div(lat_start - 1, chunk_lat)
    lat_chunk_stop  = div(lat_stop  - 1, chunk_lat)
    lon_chunk_start = div(lon_start - 1, chunk_lon)
    lon_chunk_stop  = div(lon_stop  - 1, chunk_lon)

    jobs = ChunkJob3D[]
    for (it, ti) in enumerate(time_indices),
        lat_chunk in lat_chunk_start:lat_chunk_stop,
        lon_chunk in lon_chunk_start:lon_chunk_stop

        act_lat, src_lat, dst_lat = overlap_ranges(lat_chunk, chunk_lat,
                                                   lat_start, lat_stop, Ny_total)
        isnothing(act_lat) && continue
        act_lon, src_lon, dst_lon = overlap_ranges(lon_chunk, chunk_lon,
                                                   lon_start, lon_stop, Nx_total)
        isnothing(act_lon) && continue

        t_chunk = div(ti, chunk_time)
        key = plane_chunk_key(varname, meta.ndim, t_chunk, lat_chunk, lon_chunk)
        push!(jobs, ChunkJob3D(key, mod(ti, chunk_time), src_lon, src_lat,
                               dst_lon, dst_lat, it))
    end

    @info "  $varname: fetching $(length(jobs)) chunks ($(min(32, length(jobs))) concurrent)..."
    results = asyncmap(jobs; ntasks=min(32, length(jobs))) do job
        raw = fetch_raw(url, job.key, token)
        isnothing(raw) && return nothing
        tile = chunk_tile(raw, meta, job.slab, chunk_lat, chunk_lon)
        (slice   = tile[job.src_lon, job.src_lat],
         dst_lon = job.dst_lon, dst_lat = job.dst_lat,
         it      = job.it)
    end

    for r in results
        isnothing(r) && continue
        out[r.dst_lon, r.dst_lat, r.it] .= r.slice
    end
    return out
end

# ─── NetCDF output ─────────────────────────────────────────────────────────────

const CMEMS_LONG_NAMES = Dict(
    "thetao" => "Sea water potential temperature",
    "so"     => "Sea water salinity",
    "uo"     => "Eastward sea water velocity",
    "vo"     => "Northward sea water velocity",
    "zos"    => "Sea surface height above geoid",
    "deptho" => "Sea floor depth below geoid",
    # BGC
    "chl"    => "Total chlorophyll",
    "no3"    => "Nitrate",
    "nppv"   => "Total primary production of phytoplankton",
    "o2"     => "Dissolved oxygen",
    "po4"    => "Phosphate",
    "si"     => "Dissolved silicate",
)

const CMEMS_UNITS = Dict(
    "thetao" => "degrees_C",
    "so"     => "0.001",
    "uo"     => "m s-1",
    "vo"     => "m s-1",
    "zos"    => "m",
    "deptho" => "m",
    # BGC
    "chl"    => "mg m-3",
    "no3"    => "mmol m-3",
    "nppv"   => "mg m-3 day-1",
    "o2"     => "mmol m-3",
    "po4"    => "mmol m-3",
    "si"     => "mmol m-3",
)

function write_nc(path, data, variable_list,
                  longitudes, latitudes, depths, time_values::Vector{Float64})
    NCDataset(path, "c") do ds
        defDim(ds, "longitude", length(longitudes))
        defDim(ds, "latitude",  length(latitudes))
        defDim(ds, "depth",     length(depths))
        defDim(ds, "time",      length(time_values))

        lon_var = defVar(ds, "longitude", Float32, ("longitude",))
        lon_var[:] = Float32.(longitudes)
        lon_var.attrib["units"]     = "degrees_east"
        lon_var.attrib["long_name"] = "Longitude"

        lat_var = defVar(ds, "latitude", Float32, ("latitude",))
        lat_var[:] = Float32.(latitudes)
        lat_var.attrib["units"]     = "degrees_north"
        lat_var.attrib["long_name"] = "Latitude"

        depth_var = defVar(ds, "depth", Float32, ("depth",))
        depth_var[:] = Float32.(depths)
        depth_var.attrib["units"]     = "m"
        depth_var.attrib["positive"]  = "down"
        depth_var.attrib["long_name"] = "Depth"

        time_var = defVar(ds, "time", Float64, ("time",))
        time_var[:] = time_values
        time_var.attrib["units"]     = "hours since 1950-01-01"
        time_var.attrib["calendar"]  = "gregorian"
        time_var.attrib["long_name"] = "Time"

        for varname in variable_list
            haskey(data, varname) || continue
            arr = data[varname]
            var = if ndims(arr) == 4
                v = defVar(ds, varname, Float32, ("longitude", "latitude", "depth", "time"),
                           fillvalue = NaN32)
                v[:, :, :, :] = arr
                v
            elseif ndims(arr) == 3
                v = defVar(ds, varname, Float32, ("longitude", "latitude", "time"),
                           fillvalue = NaN32)
                v[:, :, :] = arr
                v
            elseif ndims(arr) == 2
                v = defVar(ds, varname, Float32, ("longitude", "latitude"),
                           fillvalue = NaN32)
                v[:, :] = arr
                v
            else
                nothing
            end
            if !isnothing(var)
                var.attrib["long_name"] = Base.get(CMEMS_LONG_NAMES, varname, varname)
                var.attrib["units"]     = Base.get(CMEMS_UNITS, varname, "")
            end
        end

        ds.attrib["source"]      = "Copernicus Marine Service (CMEMS)"
        ds.attrib["Conventions"] = "CF-1.8"
        ds.attrib["history"]     = "Downloaded by CopernicusMarine.jl (pure Julia)"
    end
end

# ─── Choosing a layout ─────────────────────────────────────────────────────────

# The request in the store at `url`: its coordinates and the indices they select, 1-based for
# longitude, latitude and depth and 0-based for time, as fetch_4d and fetch_3d take them.
function select_indices(url, token; minimum_longitude, maximum_longitude, minimum_latitude, maximum_latitude,
                        minimum_depth, maximum_depth, start_datetime, end_datetime, method)
    zmeta      = load_zmeta(url)
    longitudes = load_coordinate(url, zmeta, "longitude", token)
    latitudes  = load_coordinate(url, zmeta, "latitude",  token)
    elev_key   = haskey(zmeta["metadata"], "elevation/.zarray") ? "elevation" : "depth"
    depths     = load_coordinate(url, zmeta, elev_key, token)

    longitude_indices = coordinate_range(longitudes, minimum_longitude, maximum_longitude, method)
    latitude_indices  = coordinate_range(latitudes,  minimum_latitude,  maximum_latitude,  method)
    depth_indices     = depth_range(depths,          minimum_depth,     maximum_depth,     method)

    isempty(longitude_indices) && error("No longitudes in [$minimum_longitude, $maximum_longitude]")
    isempty(latitude_indices)  && error("No latitudes in [$minimum_latitude, $maximum_latitude]")
    isempty(depth_indices)     && error("No depths in [$minimum_depth, $maximum_depth]")

    time_indices, output_time_values = if isnothing(start_datetime)
        ([0], [0.0])
    else
        time_values = load_coordinate(url, zmeta, "time", nothing)
        indices = time_range(time_values, DateTime(start_datetime), DateTime(end_datetime))
        isempty(indices) && error("No time steps in [$start_datetime, $end_datetime]")
        (indices, time_values[indices .+ 1])
    end

    return (; url, zmeta, longitudes, latitudes, depths, longitude_indices, latitude_indices, depth_indices,
              time_indices, output_time_values)
end

# Bytes of (decompressed) chunks that fetch_4d or fetch_3d request for one variable: a chunk for each
# time step, depth level and horizontal tile, so a chunk holding several requested steps or levels
# counts once for each of them, as it is fetched.
function chunk_bytes(meta::ZarrArrayMeta, Ntime, Ndepth, latitude_indices, longitude_indices)
    chunk_lat, chunk_lon = meta.chunks[3], meta.chunks[4]
    Nlat_chunks = div(last(latitude_indices)  - 1, chunk_lat) - div(first(latitude_indices)  - 1, chunk_lat) + 1
    Nlon_chunks = div(last(longitude_indices) - 1, chunk_lon) - div(first(longitude_indices) - 1, chunk_lon) + 1
    Nplanes     = meta.ndim == 4 ? Ntime * Ndepth : meta.ndim == 3 ? Ntime : 1
    itemsize    = parse(Int, meta.dtype[3:end])
    return Nplanes * Nlat_chunks * Nlon_chunks * prod(meta.chunks) * itemsize
end

# Bytes of chunks the request in `store` (from select_indices) reads for `variables`; Inf if the store
# lacks one of them.
function request_bytes(store, variables)
    total = 0.0
    for varname in variables
        haskey(store.zmeta["metadata"], varname * "/.zarray") || return Inf
        meta = parse_array_meta(store.zmeta, varname)
        total += chunk_bytes(meta, length(store.time_indices), length(store.depth_indices),
                             store.latitude_indices, store.longitude_indices)
    end
    return total
end

layout_name(url) = contains(url, "timeChunked") ? "timeChunked" : contains(url, "geoChunked") ? "geoChunked" : basename(url)
format_bytes(b) = isinf(b) ? "n/a" : b ≥ 1e9 ? "$(round(b / 1e9, digits=1)) GB" : "$(round(b / 1e6, digits=1)) MB"

# ─── Pure-Julia download ───────────────────────────────────────────────────────

function subset_via_zarr(;
    dataset_id::String,
    variable  = nothing,
    variables = nothing,
    username::String,
    password::String,
    output_directory::String,
    output_filename::String,
    minimum_longitude::Real,
    maximum_longitude::Real,
    minimum_latitude::Real,
    maximum_latitude::Real,
    minimum_depth::Union{Real,Nothing} = nothing,
    maximum_depth::Union{Real,Nothing} = nothing,
    start_datetime::Union{String,Nothing} = nothing,
    end_datetime::Union{String,Nothing}   = nothing,
    skip_existing::Bool = true,
    coordinates_selection_method::String  = "outside",
    kwargs...
)
    output_path = joinpath(output_directory, output_filename)
    skip_existing && isfile(output_path) && return output_path
    mkpath(output_directory)

    variable_list = let v = something(variable, variables, nothing)
        isnothing(v) ? String[] :
        v isa AbstractArray ? String[string(x) for x in v] : [string(v)]
    end
    isempty(variable_list) && error("No variables specified")

    isempty(username) && error("No CMEMS username (set COPERNICUS_USERNAME or pass username=...)")
    isempty(password) && error("No CMEMS password (set COPERNICUS_PASSWORD or pass password=...)")

    @info "CopernicusMarine.jl (zarr)  dataset=$dataset_id  vars=$(variable_list)"
    @info "  lon=[$minimum_longitude, $maximum_longitude]  lat=[$minimum_latitude, $maximum_latitude]"
    isnothing(start_datetime) || @info "  $start_datetime → $end_datetime"

    token = get_token(username, password)

    # The request in each layout of the dataset, and the one needing the fewest bytes of chunks
    @info "  Loading coordinates..."
    stores = [select_indices(url, token; minimum_longitude, maximum_longitude, minimum_latitude, maximum_latitude,
                             minimum_depth, maximum_depth, start_datetime, end_datetime,
                             method = coordinates_selection_method)
              for url in zarr_urls(dataset_id, variable_list)]
    bytes  = [request_bytes(store, variable_list) for store in stores]
    store  = stores[argmin(bytes)]
    (; url, zmeta, longitudes, latitudes, depths, longitude_indices, latitude_indices, depth_indices,
       time_indices, output_time_values) = store

    @info "  zarr=$url"
    length(stores) > 1 && @info "  chunks to read: " *
        join(("$(layout_name(s.url)) $(format_bytes(b))" for (s, b) in zip(stores, bytes)), ", ")
    @info "  $(length(longitude_indices)) lon × $(length(latitude_indices)) lat × $(length(depth_indices)) depth"
    isnothing(start_datetime) || @info "  $(length(time_indices)) time step(s)"

    data = Dict{String,Array{Float32}}()
    for varname in variable_list
        @info "  Fetching $varname..."
        meta = parse_array_meta(zmeta, varname)
        if meta.ndim == 4
            data[varname] = fetch_4d(url, meta, varname,
                                     time_indices, depth_indices,
                                     latitude_indices, longitude_indices, token)
        elseif meta.ndim == 3
            data[varname] = fetch_3d(url, meta, varname,
                                     time_indices, latitude_indices, longitude_indices, token)
        elseif meta.ndim == 2
            data[varname] = fetch_3d(url, meta, varname,
                                     [0], latitude_indices, longitude_indices, token)[:, :, 1]
        else
            @warn "  Skipping $varname: unsupported ndim=$(meta.ndim)"
        end
    end

    # Normalise to positive-ascending depth for NumericalEarth compatibility.
    # The raw coordinate may be negative-ascending elevation, positive-descending
    # depth, or already positive-ascending depth depending on which Zarr key was
    # resolved; sort explicitly on magnitude instead of assuming a convention.
    selected_depths = depths[depth_indices]
    depth_order = sortperm(abs.(selected_depths))
    depths_out  = abs.(selected_depths)[depth_order]
    for varname in variable_list
        haskey(data, varname) || continue
        ndims(data[varname]) == 4 && (data[varname] = data[varname][:, :, depth_order, :])
    end

    @info "  Writing $output_path..."
    write_nc(output_path, data, variable_list,
             longitudes[longitude_indices], latitudes[latitude_indices],
             depths_out, output_time_values)

    @info "  Done: $(round(filesize(output_path) / 1024 / 1024, digits=1)) MB"
    return output_path
end
