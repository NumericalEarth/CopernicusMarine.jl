using CopernicusMarine
using Test
using Dates
using NCDatasets: NCDataset, dimnames

const CM = CopernicusMarine

const CM_USERNAME = get(ENV, "COPERNICUS_USERNAME",
                     get(ENV, "COPERNICUSMARINE_SERVICE_USERNAME", ""))
const CM_PASSWORD = get(ENV, "COPERNICUS_PASSWORD",
                     get(ENV, "COPERNICUSMARINE_SERVICE_PASSWORD", ""))
const HAS_CM_CREDENTIALS = !isempty(CM_USERNAME) && !isempty(CM_PASSWORD)

@testset "CopernicusMarine.jl" begin

    @testset "cli_arguments translation" begin
        @test CM.cli_arguments(pairs((;))) == String[]

        @test CM.cli_arguments(pairs((output_directory = "data",))) ==
              ["--output-directory", "data"]

        @test CM.cli_arguments(pairs((minimum_longitude = -5,))) ==
              ["--minimum-longitude", "-5"]

        @test CM.cli_arguments(pairs((overwrite = true,))) == ["--overwrite"]

        @test CM.cli_arguments(pairs((overwrite = false, filter = nothing))) == String[]

        @test CM.cli_arguments(pairs((variable = ["chl", "o2"],))) ==
              ["--variable", "chl", "--variable", "o2"]

        args = CM.cli_arguments(pairs((
            dataset_id = "cmems_mod_ibi_bgc_anfc",
            variable = ["chl", "o2"],
            minimum_longitude = -5,
            overwrite = true,
            disable_progress_bar = false,
            output_directory = "data",
        )))
        @test args == [
            "--dataset-id", "cmems_mod_ibi_bgc_anfc",
            "--variable", "chl", "--variable", "o2",
            "--minimum-longitude", "-5",
            "--overwrite",
            "--output-directory", "data",
        ]

        # Regression: a bare NamedTuple (not wrapped in `pairs`) iterates its
        # *values* rather than key=>value pairs, silently mangling string/vector
        # fields and throwing a BoundsError on the first scalar Real field. This
        # is the exact `cli_kwargs` shape `subset_via_executable` builds.
        cli_kwargs = (
            dataset_id         = "cmems_mod_glo_phy_my_0.083deg_P1D-m",
            variable            = ["thetao", "so"],
            minimum_longitude   = 3.0,
            maximum_longitude   = 6.0,
            minimum_depth       = nothing,
            force_download      = true,
        )
        @test CM.cli_arguments(pairs(cli_kwargs)) == [
            "--dataset-id", "cmems_mod_glo_phy_my_0.083deg_P1D-m",
            "--variable", "thetao", "--variable", "so",
            "--minimum-longitude", "3.0",
            "--maximum-longitude", "6.0",
            "--force-download",
        ]
        @test_throws BoundsError CM.cli_arguments(cli_kwargs)
    end

    @testset "asset selection" begin
        name = CM.asset_name()
        @test name isa String
        @test !isempty(name)

        if Sys.iswindows()
            @test name == "copernicusmarine.exe"
        elseif Sys.isapple()
            @test name == (Sys.ARCH === :aarch64 ? "copernicusmarine_macos-arm64.cli" :
                                                    "copernicusmarine_macos-x86_64.cli")
        elseif Sys.islinux()
            glibc = CM.glibc_version()
            expected = (glibc !== nothing && glibc >= v"2.39") ?
                       "copernicusmarine_linux-glibc-2.39.cli" :
                       "copernicusmarine_linux-glibc-2.35.cli"
            @test name == expected
            @test glibc === nothing || glibc isa VersionNumber
        end

        url = CM.asset_url()
        @test startswith(url, "https://github.com/mercator-ocean/copernicus-marine-toolbox/releases/download/")
        @test occursin("v$(CM.TOOLBOX_VERSION)", url)
        @test endswith(url, name)
    end

    @testset "public API surface" begin
        for f in (subset, describe, login)
            @test f isa Function
        end
        @test :subset in names(CopernicusMarine)
        @test :describe in names(CopernicusMarine)
        @test :login in names(CopernicusMarine)

        # `get` exists but is intentionally not exported (clashes with Base.get)
        @test CM.get isa Function
        @test !(:get in names(CopernicusMarine))
    end

    @testset "scratch directory" begin
        @test isassigned(CM.SCRATCH)
        @test isdir(CM.SCRATCH[])
    end

    @testset "executable detection" begin
        result = CM.has_executable()
        @test result isa Bool
        # ARM64 Linux: the binary is x86_64-only and must not be attempted
        if Sys.islinux() && Sys.ARCH === :aarch64
            @test result == false
        end
    end

    # Downloads (~50 MB) and runs the standalone binary. Needs network, no credentials.
    @testset "executable download and invocation" begin
        if !CM.has_executable()
            @info "Skipping executable tests: no usable binary on this platform (ARM64?)"
            @test_skip "no executable"
        else
            exe = CM.executable()
            @test isfile(exe)
            @test exe == CM.executable()  # cached: second call returns same path

            version_output = read(`$exe --version`, String)
            @test occursin(CM.TOOLBOX_VERSION, version_output)

            help_output = read(`$exe --help`, String)
            @test occursin("subset", help_output)
            @test occursin("describe", help_output)
        end
    end

    # ── Zarr backend unit tests (no network, no credentials) ──────────────────

    @testset "Zarr: _overlap_ranges" begin
        # Chunk 0 of size 4 against global [1,4]: full overlap
        act, src, dst = CM.overlap_ranges(0, 4, 1, 4, 8)
        @test act == 4
        @test src == 1:4
        @test dst == 1:4

        # Chunk 1 of size 4 against global [1,4]: no overlap (chunk covers [5,8])
        act2, src2, dst2 = CM.overlap_ranges(1, 4, 1, 4, 8)
        @test isnothing(act2)

        # Partial overlap: chunk 0 covers [1,4], global [3,6]
        act3, src3, dst3 = CM.overlap_ranges(0, 4, 3, 6, 8)
        @test act3 == 4
        @test src3 == 3:4   # positions 3-4 within the chunk
        @test dst3 == 1:2   # positions 1-2 in the output

        # Last chunk may be smaller than chunk_size
        act4, src4, dst4 = CM.overlap_ranges(1, 4, 5, 6, 6)
        @test act4 == 2     # only 2 elements in the last chunk (6 total, chunk_size=4)
        @test src4 == 1:2
        @test dst4 == 1:2
    end

    @testset "Zarr: chunk_tile selects the in-chunk time slab" begin
        # Chunk (time 3, depth 2, lat 2, lon 4): value = 1000t + 100d + 10lat + lon (0-based), C order
        values = Float32[1000t + 100d + 10y + x for x in 0:3, y in 0:1, d in 0:1, t in 0:2][:]
        raw  = collect(reinterpret(UInt8, values))
        meta = CM.ZarrArrayMeta((3, 2, 2, 4), 4, (3, 2, 2, 4), "<f4", nothing, nothing, nothing, nothing)
        tile = CM.chunk_tile(raw, meta, 2 * 2 + 1, 2, 4)
        @test size(tile) == (4, 2)
        @test tile[1, 1] == 2100
        @test tile[4, 2] == 2113
    end

    @testset "Zarr: _depth_range" begin
        # Positive-down convention (geoChunked's `depth`): [0.494, 1.541, 2.646, 5.079, 10.0]
        depths_pos = Float64[0.494, 1.541, 2.646, 5.079, 10.0]
        # searchsortedlast(v, 5.0) stops before 5.079, so max depth 5.0 → indices 1:3
        @test CM.depth_range(depths_pos, 0.0, 5.0, "inside") == 1:3
        @test CM.depth_range(depths_pos, nothing, nothing, "inside") == 1:5
        # "outside" reaches 5.079 to enclose 5.0
        @test CM.depth_range(depths_pos, 0.0, 5.0, "outside") == 1:4
        @test CM.depth_range(depths_pos, 0.0, nothing, "outside") == 1:5

        # Negative elevation convention (timeChunked's `elevation`): [-10.0, -5.079, -2.646, -1.541, -0.494]
        # depth range [0, 5] maps to elevation range [-5, 0]
        # searchsortedfirst(v, -5.0) skips -5.079 (< -5.0), returns index 3 (-2.646)
        depths_neg = Float64[-10.0, -5.079, -2.646, -1.541, -0.494]
        @test CM.depth_range(depths_neg, 0.0, 5.0, "inside") == 3:5
        @test CM.depth_range(depths_neg, nothing, nothing, "inside") == 1:5
        @test CM.depth_range(depths_neg, 0.0, 5.0, "outside") == 2:5
    end

    @testset "Zarr: coordinates_selection_method" begin
        longitudes = collect(0.0:0.25:2.0)

        @test CM.coordinate_range(longitudes, 0.3, 1.1, "inside")  == 3:5
        @test CM.coordinate_range(longitudes, 0.3, 1.1, "outside") == 2:6
        @test CM.coordinate_range(longitudes, 0.3, 1.1, "nearest") == 2:5

        # Bounds on grid points select the same points either way
        @test CM.coordinate_range(longitudes, 0.5, 1.0, "inside")  == 3:5
        @test CM.coordinate_range(longitudes, 0.5, 1.0, "outside") == 3:5

        # A single point, as NumericalEarth requests for a nearest-neighbour column
        @test CM.coordinate_range(longitudes, 0.6, 0.6, "inside")  == 4:3
        @test CM.coordinate_range(longitudes, 0.6, 0.6, "nearest") == 3:3

        # Bounds past the ends are clamped to the available coordinates
        @test CM.coordinate_range(longitudes, -1.0, 3.0, "outside") == 1:9
        @test CM.coordinate_range(longitudes, -1.0, 3.0, "nearest") == 1:9

        @test_throws ArgumentError CM.coordinate_range(longitudes, 0.3, 1.1, "strict-inside")
    end

    @testset "Zarr: chunk bytes choose the layout" begin
        # GLORYS daily physics: the same array in both layouts
        shape = (12381, 50, 2041, 4320)
        geo   = CM.ZarrArrayMeta(shape, 4, (2081, 1, 16, 16),  "<i2", nothing, nothing, nothing, nothing)
        time  = CM.ZarrArrayMeta(shape, 4, (1, 1, 512, 2048), "<i2", nothing, nothing, nothing, nothing)

        # One chunk per time step, depth level and tile: lat 1:16 is one tile; lon 1:32 two geo tiles, one time tile
        @test CM.chunk_bytes(geo,  1, 1, 1:16, 1:32) == 2 * 2081 * 16 * 16 * 2
        @test CM.chunk_bytes(time, 1, 1, 1:16, 1:32) == 1 * 512 * 2048 * 2
        @test CM.chunk_bytes(geo,  3, 2, 1:16, 1:32) == 6 * CM.chunk_bytes(geo, 1, 1, 1:16, 1:32)

        # One day of a regional box at all depths (986 × 148, as a nested-model boundary): timeChunked
        lat, lon = 1601:1748, 1201:2186
        @test CM.chunk_bytes(time, 1, 50, lat, lon) < CM.chunk_bytes(geo, 1, 50, lat, lon) / 50

        # Ten years at a single point: geoChunked
        @test CM.chunk_bytes(geo, 3650, 50, 1600:1600, 1200:1200) < CM.chunk_bytes(time, 3650, 50, 1600:1600, 1200:1200)

        # 3-D (time, lat, lon) variables such as zos are padded to 4-D with a leading 1
        zos = CM.ZarrArrayMeta((1, 12381, 2041, 4320), 3, (1, 2081, 16, 16), "<i2", nothing, nothing, nothing, nothing)
        @test CM.chunk_bytes(zos, 2, 50, 1:16, 1:16) == 2 * 2081 * 16 * 16 * 2

        # A store lacking a variable is never chosen
        store = (zmeta = Dict("metadata" => Dict{String,Any}()), time_indices = [0], depth_indices = 1:1,
                 latitude_indices = 1:1, longitude_indices = 1:1)
        @test CM.request_bytes(store, ["uo"]) == Inf
    end

    @testset "Zarr: _time_range" begin
        epoch = DateTime(1950, 1, 1)
        # hours since 1950-01-01 for each day in Jan 2000
        t_values = Float64[(DateTime(2000, 1, d) - epoch).value ÷ 3_600_000 for d in 1:5]

        # 3 days within range (0-based indices)
        idxs = CM.time_range(t_values, DateTime("2000-01-02"), DateTime("2000-01-04"))
        @test idxs == [1, 2, 3]   # day 2 → index 1, day 3 → index 2, day 4 → index 3

        # Single day
        @test CM.time_range(t_values, DateTime("2000-01-01"), DateTime("2000-01-01")) == [0]

        # Empty range (before any data)
        @test isempty(CM.time_range(t_values, DateTime("1999-01-01"), DateTime("1999-12-31")))
    end

    @testset "Zarr: known URL lookup" begin
        for id in ("cmems_mod_glo_phy_my_0.083deg_P1D-m",
                   "cmems_mod_glo_phy_my_0.083deg_P1M-m",
                   "cmems_mod_glo_bgc_my_0.25deg_P1D-m",
                   "cmems_mod_glo_bgc_my_0.25deg_P1M-m")
            url = CM.zarr_url(id)
            @test occursin("geoChunked", url)
            @test occursin("s3.waw3-1.cloudferro.com", url)
            @test endswith(url, ".zarr")

            # Both layouts, geoChunked first
            urls = CM.zarr_urls(id)
            @test length(urls) == 2
            @test first(urls) == url
            @test occursin("timeChunked", last(urls))
        end

        # BGC uses a different bucket (geo-018) from physics (geo-025)
        @test occursin("mdl-arco-geo-018", CM.zarr_url("cmems_mod_glo_bgc_my_0.25deg_P1D-m"))
        @test occursin("mdl-arco-geo-025", CM.zarr_url("cmems_mod_glo_phy_my_0.083deg_P1D-m"))
    end

    @testset "subset reads credentials from ENV by default" begin
        # The module defines its own `get(; kwargs...)`, which must not shadow `Base.get` here
        mktempdir() do dir
            touch(joinpath(dir, "existing.nc"))
            path = CM.subset(dataset_id        = "cmems_mod_glo_phy_my_0.083deg_P1D-m",
                             variable          = ["thetao"],
                             output_directory  = dir,
                             output_filename   = "existing.nc",
                             minimum_longitude = 3.0,
                             maximum_longitude = 4.0,
                             minimum_latitude  = -55.0,
                             maximum_latitude  = -54.0)
            @test path == joinpath(dir, "existing.nc")
        end
    end

    @testset "Zarr: plane chunk keys" begin
        @test CM.plane_chunk_key("zos", 3, 4, 1, 2) == "zos/4.1.2"
        @test CM.plane_chunk_key("deptho", 2, 0, 1, 2) == "deptho/1.2"
    end

    @testset "Zarr download integration test" begin
        # Only run if CMEMS credentials are available
        if HAS_CM_CREDENTIALS
            @info "CMEMS credentials found - running Zarr download test"
            out = joinpath(tempdir(), "cmtest_$(getpid())_zarr.nc")
            try
                path = CM.subset_via_zarr(
                    dataset_id        = "cmems_mod_glo_phy_my_0.083deg_P1D-m",
                    variable          = ["thetao"],
                    username          = CM_USERNAME,
                    password          = CM_PASSWORD,
                    output_directory  = tempdir(),
                    output_filename   = basename(out),
                    minimum_longitude = 3.0,
                    maximum_longitude = 4.0,
                    minimum_latitude  = -55.0,
                    maximum_latitude  = -54.0,
                    minimum_depth     = 0.0,
                    maximum_depth     = 10.0,
                    start_datetime    = "2000-01-01T00:00:00",
                    end_datetime      = "2000-01-01T00:00:00",
                    skip_existing     = false,
                )
                @test isfile(path)
                @test filesize(path) > 0
                NCDataset(path) do ds
                    @test haskey(ds, "thetao")
                    @test !all(ismissing, ds["thetao"][:, :, :, :])
                end
                @info "Successfully downloaded Zarr test data" path
            finally
                rm(out; force=true)
            end

            # Static datasets are split into parts; deptho lives in the bathymetry part
            static_out = joinpath(tempdir(), "cmtest_$(getpid())_zarr_static.nc")
            try
                path = CM.subset_via_zarr(
                    dataset_id        = "cmems_mod_glo_phy_my_0.083deg_static",
                    variable          = ["deptho"],
                    username          = CM_USERNAME,
                    password          = CM_PASSWORD,
                    output_directory  = tempdir(),
                    output_filename   = basename(static_out),
                    minimum_longitude = 3.0,
                    maximum_longitude = 4.0,
                    minimum_latitude  = -55.0,
                    maximum_latitude  = -54.0,
                    skip_existing     = false,
                )
                NCDataset(path) do ds
                    @test dimnames(ds["deptho"]) == ("longitude", "latitude")
                    deptho = ds["deptho"][:, :]
                    @test size(deptho) == (ds.dim["longitude"], ds.dim["latitude"])
                    @test all(d -> ismissing(d) || d > 0, deptho)
                    @test !all(ismissing, deptho)
                end
            finally
                rm(static_out; force=true)
            end
        else
            @info "Skipping Zarr download test - no CMEMS credentials available"
            @test_skip true
        end
    end

    @testset "Executable download integration test" begin
        # Only run if CMEMS credentials and a usable toolbox binary are available
        if HAS_CM_CREDENTIALS && CM.has_executable()
            @info "CMEMS credentials found - running executable download test"
            out = joinpath(tempdir(), "cmtest_$(getpid())_executable.nc")
            try
                path = CM.subset_via_executable(
                    dataset_id        = "cmems_mod_glo_phy_my_0.083deg_P1D-m",
                    variable          = ["thetao"],
                    username          = CM_USERNAME,
                    password          = CM_PASSWORD,
                    output_directory  = tempdir(),
                    output_filename   = basename(out),
                    minimum_longitude = 3.0,
                    maximum_longitude = 4.0,
                    minimum_latitude  = -55.0,
                    maximum_latitude  = -54.0,
                    minimum_depth     = 0.0,
                    maximum_depth     = 10.0,
                    start_datetime    = "2000-01-01T00:00:00",
                    end_datetime      = "2000-01-01T00:00:00",
                    skip_existing     = false,
                )
                @test isfile(path)
                @test filesize(path) > 0
                NCDataset(path) do ds
                    @test haskey(ds, "thetao")
                    @test !all(ismissing, ds["thetao"][:, :, :, :])
                end
                @info "Successfully downloaded executable test data" path
            finally
                rm(out; force=true)
            end
        else
            @info "Skipping executable download test - no CMEMS credentials or no usable binary available"
            @test_skip true
        end
    end

end
