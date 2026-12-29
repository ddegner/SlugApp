// Read only the columns used by tools/build_offline_places.py. The Swift worker owns
// the network, cancellation and SQLite transaction. One context serves one download.
const groups = new Map()
const fields = ['country', 'subtype', 'is_land', 'names.primary', 'division_id']

function range(columns) {
    const starts = columns.map(c => Number(c.dictionary_page_offset ?? c.data_page_offset))
    const ends = columns.map((c, i) => starts[i] + Number(c.total_compressed_size))
    return [Math.min(...starts), Math.max(...ends)]
}

function candidates(footer, country) {
    const {schema, row_groups} = Parquet.parquetMetadata(footer, {geoparquet: false})
    const result = []
    for (const group of row_groups) {
        const columns = Object.fromEntries(group.columns.map(({meta_data: c}) => [c.path_in_schema.join('.'), c]))
        const stats = columns.country.statistics
        if (country < stats?.min_value || country > stats?.max_value) continue
        const rows = Number(group.num_rows)
        const [start, end] = range(fields.map(key => columns[key]))
        const id = groups.size
        groups.set(id, {schema, rows, columns, country, start})
        result.push([id, start, end])
    }
    return result
}

function column(group, key, bytes, start) {
    const c = group.columns[key]
    const path = c.path_in_schema
    const schemaPath = Parquet.getSchemaPath(group.schema, path)
    const [first, end] = range([c])
    const view = new DataView(bytes.buffer, first - start, end - first)
    const rows = group.rows
    if (rows > 1000000 || c.num_values !== BigInt(rows) || c.total_uncompressed_size > 134217728n)
        throw Error('Unexpected division column')
    const decoder = {
        ...c, schemaPath, pathInSchema: path, element: schemaPath.at(-1).element, utf8: false,
        parsers: {...Parquet.DEFAULT_PARSERS, geometryFromBytes: data => data},
        compressors: { ZSTD: (data, size) => {
            if (size > 134217728) throw Error('Oversized page')
            return Parquet.decompress(data)
        }}
    }
    const pages = Parquet.readColumn({view, offset: 0}, {groupStart: 0, selectStart: 0, selectEnd: rows}, decoder)
    let values = pages.data.flatMap(chunk => Array.isArray(chunk) ? chunk : Array.from(chunk))
    // names.primary is a nested, optional leaf. Preserve missing rows when joining by row number.
    if (pages.definitionLevels?.length) {
        const max = Parquet.getMaxDefinitionLevel(schemaPath)
        let index = 0
        values = Array.from(pages.definitionLevels, level => level === max ? values[index++] : null)
    }
    if (values.length !== rows) throw Error('Incomplete division column')
    return values
}

function cities(id, bytes) {
    const group = groups.get(id)
    const read = key => column(group, key, bytes, group.start)
    const codes = read('country')
    if (!codes.includes(group.country)) return []
    const types = read('subtype'), land = read('is_land')
    const names = read('names.primary'), features = read('division_id')
    group.cities = []
    for (let i = 0; i < group.rows; i++) {
        if (codes[i] === group.country && types[i] === 'locality' && land[i] && names[i]) {
            group.cities.push({row: i, name: names[i], feature: features[i]})
        }
    }
    return group.cities.length ? [[id, ...range([group.columns.geometry])]] : []
}

function boundaries(id, bytes, insert) {
    const group = groups.get(id)
    const geometry = column(group, 'geometry', bytes, range([group.columns.geometry])[0])
    for (const {row, name, feature} of group.cities) {
        if (!geometry[row]) continue
        const {type, coordinates} = Parquet.DEFAULT_PARSERS.geometryFromBytes(geometry[row])
        if (type !== 'Polygon' && type !== 'MultiPolygon') throw Error('Unexpected division geometry')
        for (const polygon of type === 'Polygon' ? [coordinates] : coordinates) {
            const encoded = encodePolygon(polygon)
            if (encoded && !insert(feature, name, encoded.bounds, encoded.data)) return
        }
    }
    groups.delete(id)
}

// Slug pack v1 stores delta-coded rings in millionths of a degree. Unwrap
// antimeridian crossings and keep holes in the same turn as the exterior.
function encodePolygon(polygon) {
    const data = [0]
    let anchor, minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity
    for (const ring of polygon) {
        const index = data.length
        data.push(0)
        let lastX = 0, lastY = 0, previous = anchor
        for (const [longitude, latitude] of ring) {
            if (!(Math.abs(longitude) <= 180 && Math.abs(latitude) <= 90)) throw Error('Invalid coordinate')
            let x = Math.round(longitude * 1e6), y = Math.round(latitude * 1e6)
            if (previous !== undefined) x += Math.round((previous - x) / 360e6) * 360e6
            if (data[index] && lastX === x && lastY === y) continue
            if (index === 1) {
                anchor ??= x
                minX = Math.min(minX, x)
                maxX = Math.max(maxX, x)
                minY = Math.min(minY, y)
                maxY = Math.max(maxY, y)
            }
            data[index]++
            data.push(x - lastX, y - lastY)
            lastX = previous = x
            lastY = y
        }
        if (data[index] > 1 && lastX === data[index+1] && lastY === data[index+2]) {
            data.length -= 2
            data[index]--
        }
        if (data[index] >= 3) data[0]++
        else if (index === 1) return
        else data.length = index
    }
    if (data[0]) return {bounds: [minX, maxX, minY, maxY].map(v => v / 1e6), data: new Int32Array(data)}
}
