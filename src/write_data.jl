using VTKBase:
    VTKDataType,
    AbstractFieldData,
    VTKPointData,
    VTKCellData,
    VTKFieldData,
    node_type

const ArrayOrValue = Union{AbstractArray, Number, String}
const ListOfStrings = Union{Tuple{Vararg{String}}, AbstractArray{String}}

# Determine number of components of input data.
function num_components(Ndata::Integer, num_points_or_cells)
    Nc = div(Ndata, num_points_or_cells)
    if Nc * num_points_or_cells != Ndata
        throw(DimensionMismatch("incorrect dimensions of input array."))
    end
    Nc
end

_type_length(::Type{<:Union{Number, String}}) = 1
_type_length(::Type{A}) where {A <: AbstractArray} = length(A)  # here, `A` may be a StaticArray subtype

# Returns the "length" of a single element of the array.
# This is 1 in the common case where `T <: Number`.
# However, if this is an array of StaticArrays (`T <: SArray`), then the length
# is the number of elements in each SArray.
_eltype_length(::AbstractArray{T}) where {T} = _type_length(T)
_eltype_length(::Any) = 1

num_components(data::ArrayOrValue, num_points_or_cells) =
    num_components(length(data), num_points_or_cells) * _eltype_length(data)

num_components(data::AbstractArray, vtk, ::VTKPointData) =
    num_components(data, vtk.Npts)

num_components(data::AbstractArray, vtk, ::VTKCellData) =
    num_components(data, vtk.Ncls)

num_components(data::AbstractArray, vtk, ::VTKFieldData) =
    _eltype_length(data)

num_components(::Union{Number,String}, args...) = 1
num_components(data::Tuple{Vararg{String}}, args...) = 1
num_components(data::Tuple, args...) = length(data)

# This is for the NumberOfTuples attribute of FieldData.
num_field_tuples(data::ArrayOrValue) = length(data)
num_field_tuples(data::ListOfStrings) = length(data)
num_field_tuples(data::String) = 1
num_field_tuples(data::Tuple) = num_field_tuples(first(data))

# Guess from data dimensions whether data should be associated to points,
# cells or none.
function guess_data_location(data, vtk)
    N = length(data)
    if rem(N, vtk.Npts) == 0
        VTKPointData()
    elseif rem(N, vtk.Ncls) == 0
        VTKCellData()
    else
        VTKFieldData()
    end
end

guess_data_location(data::Tuple, args...) =
    guess_data_location(first(data), args...)

guess_data_location(data::Tuple{}, args...) = VTKPointData()
guess_data_location(data::AbstractString, args...) = VTKFieldData()  # a single string is always field data

# Return the VTK string representation of a numerical data type.
function datatype_str(::Type{T}) where {T <: VTKDataType}
    # Note: the VTK type names are exactly the same as the Julia type names
    # (e.g.  Float64 -> "Float64"), so that we can simply use the `string`
    # function.
    string(T)
end

datatype_str(::Type{T}) where T =
    throw(ArgumentError("data type not supported by VTK: $T"))
datatype_str(v) = datatype_str(typeof(v))
datatype_str(::Type{A}) where {A <: AbstractArray} = datatype_str(eltype(A))
datatype_str(u::AbstractArray) = datatype_str(eltype(u))
datatype_str(::ListOfStrings) = datatype_str(String)

function datatype_str(t::Tuple)
    Ts = map(eltype, t)
    T = first(Ts)
    @assert all(Ts .== T)  # all elements of the tuple must have the same eltype
    datatype_str(T)
end

# Total size of data in bytes.
sizeof_data(x) = sizeof(x)
sizeof_data(x::String) = sizeof(x) + sizeof("\0")
sizeof_data(x::AbstractArray) = length(x) * sizeof(eltype(x))
sizeof_data(x::ListOfStrings) = sum(sizeof_data, x)
sizeof_data(x::Tuple) = sum(sizeof_data, x)

write_array(io, data) = write(io, data)
write_array(io, x::String) = write(io, x, '\0')
write_array(io, x::ListOfStrings) = sum(s -> write_array(io, s), x)

function write_array(io, data::Tuple)
    n = 0
    for i in eachindex(data...), x in data
        n += write(io, x[i])
    end
    n
end

function _can_compress_in_parallel(data::AbstractArray{T}) where {T}
    # Only dense bitstype arrays can be split into VTK compression blocks in a useful way.
    data isa DenseArray && isbitstype(T) && !isempty(data)
end
_can_compress_in_parallel(data) = false

function _compression_block_size(nbytes)
    KiB = 1024
    MiB = 1024 * KiB

    # To produce hardware-independent output files, choose block size based on input
    # size, not on the number of threads.
    # Produce many blocks as soon as possible for small files while avoiding tiny blocks
    # to allow for efficient multithreading even for small files (~1 MiB).
    # Then scale up block size to a reasonable 1MiB, then again increase block size
    # until 1024 blocks to get good scaling for huge CPUs.
    # After reaching 1024 blocks, cap it at that and increase block size.
    #
    # | Input Size | Block Size | Number of Blocks |
    # |     2 MiB  |   128 KiB  |              16  |
    # |    16 MiB  |   128 KiB  |             128  |
    # |   128 MiB  |     1 MiB  |             128  |
    # |     1 GiB  |     1 MiB  |            1024  |
    # |   100 GiB  |   100 MiB  |            1024  |
    if nbytes < 128MiB
        # For small files, target 128 blocks but use minimum block size of 128 KiB.
        max(cld(nbytes, 128), 128KiB)
    else
        # For large files, target 1024 blocks but use minimum block size of 1 MiB.
        max(cld(nbytes, 1024), 1MiB)
    end
end

function _compressed_blocks(data::DenseArray{T}, compression_level) where {T}
    # Store compressed arrays as independently compressed blocks with an
    # uncompressed header containing all block sizes. Each thread can therefore
    # compress one block into a private buffer, while the final write stays
    # serial to preserve the expected block order.
    data_vec = vec(data)
    num_elements = length(data_vec)
    bytes_per_element = sizeof(T)
    nbytes = num_elements * bytes_per_element

    elements_per_block = cld(_compression_block_size(nbytes), bytes_per_element)
    num_blocks = cld(num_elements, elements_per_block)

    blocks = Vector{Vector{UInt8}}(undef, num_blocks)
    Threads.@threads for block in 1:num_blocks
        first_element = firstindex(data_vec) + (block - 1) * elements_per_block
        last_element = min(lastindex(data_vec), first_element + elements_per_block - 1)

        # Create one buffer per block.
        buf = IOBuffer()

        # Write compressed data.
        zWriter = ZlibCompressorStream(buf, level=compression_level, stop_on_end=true)
        write_array(zWriter, @view data_vec[first_element:last_element])
        write(zWriter, TranscodingStreams.TOKEN_END)
        close(zWriter) # Release allocated resources (issue #43)

        # Store compressed block in output array.
        blocks[block] = take!(buf)
        close(buf)
    end

    blocksize = elements_per_block * bytes_per_element
    last_blocksize = (num_elements - (num_blocks - 1) * elements_per_block) *
                     bytes_per_element

    return blocks, blocksize, last_blocksize
end

function _write_compressed_parallel(buf, data::DenseArray, compression_level)
    # Compress individual blocks in parallel.
    blocks, blocksize, last_blocksize = _compressed_blocks(data, compression_level)

    # Write the header.
    header = HeaderType.((length(blocks), blocksize, last_blocksize,
                          length.(blocks)...))
    write(buf, header...)

    # Write compressed blocks in the expected order.
    foreach(block -> write(buf, block), blocks)

    nothing
end

function _write_compressed_serial(buf, data, compression_level, nb)
    initpos = position(buf)

    # Write temporary data that will be replaced later with the real header.
    let header = ntuple(d -> zero(HeaderType), Val(4))
        write(buf, header...)
    end

    # Write compressed data.
    zWriter = ZlibCompressorStream(buf, level=compression_level, stop_on_end=true)
    write_array(zWriter, data)
    write(zWriter, TranscodingStreams.TOKEN_END)
    close(zWriter) # Release allocated resources (issue #43)

    # Go back to `initpos` and write real header.
    endpos = position(buf)
    compbytes = endpos - initpos - 4 * sizeof(HeaderType)
    let header = HeaderType.((1, nb, nb, compbytes))
        seek(buf, initpos)
        write(buf, header...)
        seek(buf, endpos)
    end

    nothing
end

function add_data_ascii(io::IO, x::Union{Number,AbstractString})
    print(io, " ", x)
end

function add_data_ascii(io::IO, x::AbstractArray)
    for v ∈ x
        add_data_ascii(io, v)
    end
    nothing
end

function add_data_ascii(io::IO, data::Tuple)
    for i in eachindex(data...), x in data
        add_data_ascii(io, x[i])
    end
    nothing
end

function set_num_components(xDA, vtk, data, loc)
    Nc = num_components(data, vtk, loc)
    set_attribute(xDA, "NumberOfComponents", Nc)
    nothing
end

# In the specific case of FieldData, we also need to set the number of "tuples"
# (number of elements per field component).
function set_num_components(xDA, vtk, data, loc::VTKFieldData)
    Nc = num_components(data, vtk, loc)
    Nt = num_field_tuples(data)
    set_attribute(xDA, "NumberOfComponents", Nc)
    set_attribute(xDA, "NumberOfTuples", Nt)
    nothing
end

xml_data_array_name(::Any) = "DataArray"
xml_data_array_name(::Union{String,ListOfStrings}) = "Array"

"""
    data_to_xml(
        vtk::DatasetFile, xParent::XMLElement, data,
        name::AbstractString, Nc::Union{Int,AbstractFieldData} = 1;
        component_names = nothing
    )

Add numerical data to VTK XML file.

Data is written under the `xParent` XML node.

`Nc` may be either the number of components, or the type of field data.
In the latter case, the number of components will be deduced from the data
dimensions and the type of field data.
"""
function data_to_xml(vtk, xParent, data, name,
                     Nc::Union{Int,AbstractFieldData} = 1;
                     component_names = nothing)
    xDA = new_child(xParent, xml_data_array_name(data))
    set_attribute(xDA, "type", datatype_str(data))
    set_attribute(xDA, "Name", name)
    if Nc isa Int
        set_attribute(xDA, "NumberOfComponents", Nc)
    else
        set_num_components(xDA, vtk, data, Nc)
    end
    if component_names !== nothing
        for (i, n) in enumerate(component_names)
            set_attribute(xDA, "ComponentName$(i - 1)", n) # 0-based
        end
    end
    fmt = data_format(vtk)
    if fmt === :appended
        data_to_xml_appended(vtk, xDA, data)
    elseif fmt === :ascii
        data_to_xml_ascii(vtk, xDA, data)
    else
        data_to_xml_inline(vtk, xDA, data)
    end
end

"""
    data_to_xml_appended(vtk::DatasetFile, xDA::XMLElement, data)

Add appended raw binary data to VTK XML file.

Data is written to the `vtk.buf` buffer.

When compression is enabled:

  * the data array is written in compressed form (obviously);

  * the header, written before the actual numerical data, is an array of
    HeaderType (UInt32 / UInt64) values:

        [num_blocks, blocksize, last_blocksize, compressed_blocksizes]

    All sizes are in bytes.
    The header itself is not compressed, only the data is.
    For more details, see:
     - <http://public.kitware.com/pipermail/paraview/2005-April/001391.html>
     - <http://mathema.tician.de/what-they-dont-tell-you-about-vtk-xml-binary-formats>

Otherwise, if compression is disabled, the header is just a single HeaderType value
containing the size of the data array in bytes.

"""
function data_to_xml_appended(vtk::DatasetFile, xDA::XMLElement, data)
    @assert data_format(vtk) === :appended

    buf = vtk.buf    # append buffer
    compress = vtk.compression_level > 0

    # DataArray node
    set_attribute(xDA, "format", "appended")
    set_attribute(xDA, "offset", position(buf))

    # Size of data array (in bytes).
    nb = sizeof_data(data)

    if compress && vtk.parallel_compression && _can_compress_in_parallel(data)
        _write_compressed_parallel(buf, data, vtk.compression_level)
    elseif compress
        _write_compressed_serial(buf, data, vtk.compression_level, nb)
    else
        write(buf, HeaderType(nb))  # header (uncompressed version)
        nb_write = write_array(buf, data)
        @assert nb_write == nb
    end

    xDA
end

"""
    data_to_xml_inline(vtk::DatasetFile, xDA::XMLElement, data)

Add inline, base64-encoded data to VTK XML file.
"""
function data_to_xml_inline(vtk::DatasetFile, xDA::XMLElement, data)
    @assert data_format(vtk) === :inline
    compress = vtk.compression_level > 0

    # DataArray node
    set_attribute(xDA, "format", "binary")   # here, binary means base64-encoded

    # Number of bytes of data.
    nb = sizeof_data(data)

    # Write data to a buffer, which is then base64-encoded and added to the
    # XML document.
    buf = IOBuffer()

    # NOTE: in the compressed case, the header and the data need to be
    # base64-encoded separately!!
    # That's why we don't use a single buffer that contains both, like in the
    # other data_to_xml function.
    if compress
        # Write compressed data.
        zWriter = ZlibCompressorStream(buf, level=vtk.compression_level, stop_on_end=true)
        write_array(zWriter, data)
        write(zWriter, TranscodingStreams.TOKEN_END)
        close(zWriter)
    else
        write_array(buf, data)
    end

    # Write buffer with data to XML document.
    add_text(xDA, "\n")
    if compress
        add_text(xDA, base64encode(HeaderType.((1, nb, nb, position(buf)))...))
    else
        add_text(xDA, base64encode(HeaderType(nb)))     # header (uncompressed version)
    end
    add_text(xDA, base64encode(take!(buf)))
    add_text(xDA, "\n")

    close(buf)

    xDA
end

"""
    data_to_xml_ascii(vtk::DatasetFile, xDA::XMLElement, data)

Add inline data to VTK XML file in ASCII format.
"""
function data_to_xml_ascii(vtk::VTKFile, xDA::XMLElement, data)
    @assert data_format(vtk) === :ascii
    set_attribute(xDA, "format", "ascii")
    # Collect all values in a buffer first. Adding them to the XML element one by one is very slow
    # for large arrays, since libxml2 goes through all of the existing text each time.
    io = IOBuffer()
    print(io, "\n")
    add_data_ascii(io, data)
    print(io, "\n")
    add_text(xDA, String(take!(io)))
    xDA
end

"""
    add_field_data(
        vtk::DatasetFile, data, name::AbstractString, loc::AbstractFieldData;
        component_names = nothing,
    )

Add either point or cell data to VTK file.
"""
function add_field_data(vtk::VTKFile, data, name::AbstractString,
                        loc::AbstractFieldData;
                        component_names = nothing)
    xbase = find_base_xml_node_to_add_field(vtk, loc)

    # Find or create "nodetype" (PointData, CellData or FieldData) node.
    nodetype = node_type(loc)
    xtmp = find_element(xbase, nodetype)
    xPD = (xtmp === nothing) ? new_child(xbase, nodetype) : xtmp

    # DataArray node
    xDA = data_to_xml(vtk, xPD, data, name, loc; component_names=component_names)

    xDA
end

function find_base_xml_node_to_add_field(vtk::DatasetFile, loc)
    # Find Piece node.
    xroot = root(vtk.xdoc)
    xGrid = find_element(xroot, vtk.grid_type)
    xbase = if loc === VTKFieldData()
        xGrid
    else
        find_element(xGrid, "Piece")
    end
    xbase
end

vtk_point_data(args...; kwargs...) = add_field_data(args..., VTKPointData(); kwargs...)
vtk_cell_data(args...; kwargs...) = add_field_data(args..., VTKCellData(); kwargs...)
vtk_field_data(args...; kwargs...) = add_field_data(args..., VTKFieldData(); kwargs...)

"""
    setindex!(vtk::DatasetFile, data, name::AbstractString, [field_type]; [component_names])

Add a new dataset to VTK file.

The number of components of the dataset (e.g. for scalar or vector fields) is
determined automatically from the input data dimensions.

The optional `field_type` argument should be an instance of `VTKPointData`,
`VTKCellData` or `VTKFieldData`.
It determines whether the data should be associated to grid points, cells or
none.
If not given, this is guessed from the input data size and the grid dimensions.

The optional `component_names` keyword argument allows to override the default component
names when writing vector or tensor fields. It should be a tuple or a vector of strings (see
below for an example).

# Example

Add "velocity" dataset and time scalar to VTK file.

```julia
vel = rand(3, 12, 14, 42)  # vector field
time = 42.0

vtk = vtk_grid(...)
vtk["velocity", VTKPointData(), component_names = ("Ux", "Uy", "Uz")] = vel
vtk["time", VTKFieldData()] = time

# This also works, and will generally give the same result:
vtk["velocity", component_names = ("Ux", "Uy", "Uz")] = vel
vtk["time"] = time
```
"""
function Base.setindex!(
        vtk::DatasetFile, data, name::AbstractString, loc::AbstractFieldData;
        component_names::Union{Nothing, ListOfStrings} = nothing,
    )
    add_field_data(vtk, data, name, loc; component_names = component_names)
end

function Base.setindex!(
        vtk::DatasetFile, data, name::AbstractString;
        component_names::Union{Nothing, ListOfStrings} = nothing
    )
    loc = guess_data_location(data, vtk)::AbstractFieldData
    setindex!(vtk, data, name, loc; component_names = component_names)
end

"""
    add_loc_attributes(vtk::DatasetFile, attributes, loc::AbstractFieldData)

Add attributes to point, cell, or field dataset type tags in a VTK file.
"""
function add_loc_attributes(vtk::DatasetFile, attributes, loc::AbstractFieldData)
    # Find Piece node.
    xroot = root(vtk.xdoc)
    xGrid = find_element(xroot, vtk.grid_type)

    xbase = if loc === VTKFieldData()
        xGrid
    else
        find_element(xGrid, "Piece")
    end

    # Find or create "nodetype" (PointData, CellData or FieldData) node.
    nodetype = node_type(loc)
    xtmp = find_element(xbase, nodetype)
    xPD = (xtmp === nothing) ? new_child(xbase, nodetype) : xtmp

    _set_attributes(xPD, attributes)

    return
end

# This wraps LightXML.set_attribute(s) to support attributes passed as a single
# Pair or as a tuple of Pairs.
_set_attributes(x::XMLElement, attrs::Pair) = _set_attributes(x, (attrs,))
function _set_attributes(x::XMLElement, attrs::Tuple{Vararg{Pair}})
    for (nam, val) in attrs
        set_attribute(x, string(nam), string(val))
    end
end

# Fallback (e.g. for dicts and vectors of pairs)
_set_attributes(x::XMLElement, attrs) = set_attributes(x, attrs)

"""
    setindex!(vtk::DatasetFile, attributes, loc::AbstractFieldData)

Add attributes to point, cell, or field dataset type in a VTK file.

# Example

Add "HigherOrderDegrees" dataset and cell dataset type attribute to VTK file.

```julia
vtk = vtk_grid(...)
vtk["HigherOrderDegrees", VTKCellData()] = [2; 3; 12]
vtk[VTKCellData()] = Dict("HigherOrderDegrees" => "HigherOrderDegrees")
```

Note that all three are possible and equivalent:

```julia
vtk[VTKCellData()] = Dict("HigherOrderDegrees" => "HigherOrderDegrees")
vtk[VTKCellData()] = "HigherOrderDegrees" => "HigherOrderDegrees"
vtk[VTKCellData()] = ("HigherOrderDegrees" => "HigherOrderDegrees",)
```
"""
function Base.setindex!(vtk::DatasetFile, attributes, loc::AbstractFieldData)
    add_loc_attributes(vtk, attributes, loc)
end
