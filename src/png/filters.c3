module image::png::filters;
import std::math;

excuse INVALID_FILTER;

<* PNG scanline filter type byte (RFC 2083). *>
constset FilterType : inline char
{
	NONE = 0,
	SUB = 1,
	UP = 2,
	AVERAGE = 3,
	PAETH = 4,
}

<* Strategy for choosing each scanline's PNG filter during encoding. *>
enum FilterStrategy : char
{
	ADAPTIVE,
	NONE,
	SUB,
	UP,
	AVERAGE,
	PAETH,
}

fn char paeth_predictor(int a, int b, int c) @private @inline
{
	int p = a + b - c;
	int pa = math::abs(p - a);
	int pb = math::abs(p - b);
	int pc = math::abs(p - c);
	if (pa <= pb && pa <= pc) return (char)a;
	if (pb <= pc) return (char)b;
	return (char)c;
}

// Signed residual magnitude in [0, 128] for the PNG minimum-sum heuristic.
fn ulong abs_residual(char v) @private @inline
{
	return v < 128 ? (ulong)v : (ulong)(256u - (uint)v);
}

fn ulong score_none(char[] raw) @private
{
	ulong score = 0;
	foreach (v : raw) score += abs_residual(v);
	return score;
}

fn ulong filter_sub(char[] dst, char[] raw, sz bpp, ulong limit) @private
{
	ulong score = 0;
	for (sz i = 0; i < bpp; i++)
	{
		char f = raw[i];
		dst[i] = f;
		score += abs_residual(f);
	}
	if (score >= limit) return score;
	for (sz i = bpp; i < raw.len; i++)
	{
		char f = raw[i] - raw[i - bpp];
		dst[i] = f;
		score += abs_residual(f);
		if (score >= limit) return score;
	}
	return score;
}

fn ulong filter_up(char[] dst, char[] raw, char[] prev, ulong limit) @private
{
	ulong score = 0;
	if (prev.len == 0)
	{
		foreach (i, v : raw)
		{
			dst[i] = v;
			score += abs_residual(v);
			if (score >= limit) return score;
		}
		return score;
	}
	for (sz i = 0; i < raw.len; i++)
	{
		char f = raw[i] - prev[i];
		dst[i] = f;
		score += abs_residual(f);
		if (score >= limit) return score;
	}
	return score;
}

fn ulong filter_average(char[] dst, char[] raw, char[] prev, sz bpp, ulong limit) @private
{
	ulong score = 0;
	if (prev.len == 0)
	{
		for (sz i = 0; i < bpp; i++)
		{
			char f = raw[i];
			dst[i] = f;
			score += abs_residual(f);
		}
		if (score >= limit) return score;
		for (sz i = bpp; i < raw.len; i++)
		{
			char f = raw[i] - (raw[i - bpp] >> 1);
			dst[i] = f;
			score += abs_residual(f);
			if (score >= limit) return score;
		}
		return score;
	}
	for (sz i = 0; i < bpp; i++)
	{
		char f = raw[i] - (prev[i] >> 1);
		dst[i] = f;
		score += abs_residual(f);
	}
	if (score >= limit) return score;
	for (sz i = bpp; i < raw.len; i++)
	{
		char f = raw[i] - (char)(((uint)raw[i - bpp] + (uint)prev[i]) >> 1);
		dst[i] = f;
		score += abs_residual(f);
		if (score >= limit) return score;
	}
	return score;
}

fn ulong filter_paeth(char[] dst, char[] raw, char[] prev, sz bpp, ulong limit) @private
{
	if (prev.len == 0) return filter_sub(dst, raw, bpp, limit);

	ulong score = 0;
	// With a = 0 and c = 0, paeth_predictor(0, b, 0) is always b.
	for (sz i = 0; i < bpp; i++)
	{
		char f = raw[i] - prev[i];
		dst[i] = f;
		score += abs_residual(f);
	}
	if (score >= limit) return score;
	for (sz i = bpp; i < raw.len; i++)
	{
		char f = raw[i] - paeth_predictor(raw[i - bpp], prev[i], prev[i - bpp]);
		dst[i] = f;
		score += abs_residual(f);
		if (score >= limit) return score;
	}
	return score;
}

<*
 Filter raw pixel rows into PNG scanlines, each prefixed with its 1-byte filter type.

 @param [in] pixels : "Raw row-major pixel bytes"
 @param [out] scanlines : "Destination buffer for filtered scanlines"
 @param width : "Image width in pixels"
 @param height : "Image height in pixels"
 @param bytes_per_pixel : "Bytes per pixel across all channels"
 @param strategy : "Filter selection strategy"
 @require width > 0 && height > 0 : "Image dimensions must be positive"
 @require bytes_per_pixel > 0 : "Bytes per pixel must be positive"
 @require pixels.len >= (sz)height * (sz)width * bytes_per_pixel : "Pixel buffer too short"
 @require scanlines.len >= (sz)height * ((sz)width * bytes_per_pixel + 1) : "Scanline buffer too small"
*>
fn void encode_scanlines(
	char[] pixels,
	char[] scanlines,
	uint width,
	uint height,
	sz bytes_per_pixel,
	FilterStrategy strategy = ADAPTIVE
) => @pool()
{
	sz row_bytes = (sz)width * bytes_per_pixel;
	sz stride = row_bytes + 1;

	if (strategy != ADAPTIVE)
	{
		for (uint y = 0; y < height; y++)
		{
			char[] raw = pixels[(sz)y * row_bytes : row_bytes];
			char[] prev = y > 0 ? pixels[(sz)(y - 1) * row_bytes : row_bytes] : {};
			sz row_start = (sz)y * stride;
			char[] dst = scanlines[row_start + 1 : row_bytes];

			switch (strategy)
			{
				case NONE:
					scanlines[row_start] = FilterType.NONE;
					dst[..] = raw[..];
				case SUB:
					scanlines[row_start] = FilterType.SUB;
					filter_sub(dst, raw, bytes_per_pixel, ulong::max);
				case UP:
					scanlines[row_start] = FilterType.UP;
					filter_up(dst, raw, prev, ulong::max);
				case AVERAGE:
					scanlines[row_start] = FilterType.AVERAGE;
					filter_average(dst, raw, prev, bytes_per_pixel, ulong::max);
				case PAETH:
					scanlines[row_start] = FilterType.PAETH;
					filter_paeth(dst, raw, prev, bytes_per_pixel, ulong::max);
				case ADAPTIVE:
					unreachable();
			}
		}
		return;
	}

	// Two scratch rows let each winning candidate swap in O(1) without extra copies.
	char[] best_buf = alloc::alloc_array(tmem, char, row_bytes);
	char[] cand_buf = alloc::alloc_array(tmem, char, row_bytes);

	for (uint y = 0; y < height; y++)
	{
		char[] raw = pixels[(sz)y * row_bytes : row_bytes];
		char[] prev = y > 0 ? pixels[(sz)(y - 1) * row_bytes : row_bytes] : {};
		sz row_start = (sz)y * stride;

		FilterType best_filter = FilterType.NONE;
		ulong best_score = score_none(raw);

		if (best_score > 0)
		{
			ulong sub_score = filter_sub(cand_buf, raw, bytes_per_pixel, best_score);
			if (sub_score < best_score)
			{
				best_score = sub_score;
				best_filter = FilterType.SUB;
				@swap(best_buf, cand_buf);
			}
		}

		// On row 0 prev is all zeros, so Up matches None and Paeth matches Sub.
		if (y > 0 && best_score > 0)
		{
			ulong up_score = filter_up(cand_buf, raw, prev, best_score);
			if (up_score < best_score)
			{
				best_score = up_score;
				best_filter = FilterType.UP;
				@swap(best_buf, cand_buf);
			}
		}

		if (best_score > 0)
		{
			ulong avg_score = filter_average(cand_buf, raw, prev, bytes_per_pixel, best_score);
			if (avg_score < best_score)
			{
				best_score = avg_score;
				best_filter = FilterType.AVERAGE;
				@swap(best_buf, cand_buf);
			}
		}

		if (y > 0 && best_score > 0)
		{
			ulong paeth_score = filter_paeth(cand_buf, raw, prev, bytes_per_pixel, best_score);
			if (paeth_score < best_score)
			{
				best_score = paeth_score;
				best_filter = FilterType.PAETH;
				@swap(best_buf, cand_buf);
			}
		}

		scanlines[row_start] = best_filter;
		scanlines[row_start + 1 : row_bytes] = (best_filter == FilterType.NONE ? raw : best_buf)[..];
	}
}

<*
 Undo the per-row filters in place; each row is a filter byte followed by the row data.

 @param [inout] scanlines : "Filtered scanline buffer reconstructed in place"
 @param width : "Image width in pixels"
 @param height : "Image height in pixels"
 @param bytes_per_pixel : "Bytes per pixel across all channels"
 @require scanlines.len >= (sz)height * ((sz)width * bytes_per_pixel + 1) : "Scanline data too short"

 @return? INVALID_FILTER
*>
fn void? reconstruct(char[] scanlines, uint width, uint height, sz bytes_per_pixel)
{
	sz row_bytes = (sz)width * bytes_per_pixel;
	sz stride = row_bytes + 1;

	for (uint y = 0; y < height; y++)
	{
		sz row_start = (sz)y * stride;
		char[] row = scanlines[row_start + 1 : row_bytes];
		char[] prev_row = y > 0 ? scanlines[row_start - stride + 1 : row_bytes] : {};

		switch ((FilterType)scanlines[row_start])
		{
			case NONE:
				break;
			case SUB:
				for (sz i = bytes_per_pixel; i < row.len; i++) row[i] += row[i - bytes_per_pixel];
			case UP:
				foreach (i, up : prev_row) row[i] += up;
			case AVERAGE:
				for (sz i = 0; i < row.len; i++)
				{
					uint left = i >= bytes_per_pixel ? row[i - bytes_per_pixel] : 0;
					uint up = y > 0 ? prev_row[i] : 0;
					row[i] += (char)((left + up) / 2);
				}
			case PAETH:
				for (sz i = 0; i < row.len; i++)
				{
					int a = i >= bytes_per_pixel ? row[i - bytes_per_pixel] : 0;
					int b = y > 0 ? prev_row[i] : 0;
					int c = i >= bytes_per_pixel && y > 0 ? prev_row[i - bytes_per_pixel] : 0;
					row[i] += paeth_predictor(a, b, c);
				}
			default:
				return INVALID_FILTER~;
		}
	}
}

<*
 Copy the row data out of filtered scanlines, dropping each row's filter byte.

 @param [in] scanlines : "Reconstructed scanline buffer"
 @param [out] output : "Tightly packed pixel buffer"
 @param width : "Image width in pixels"
 @param height : "Image height in pixels"
 @param bytes_per_pixel : "Bytes per pixel across all channels"
 @require scanlines.len >= (sz)height * ((sz)width * bytes_per_pixel + 1) : "Scanline data too short"
 @require output.len >= (sz)height * (sz)width * bytes_per_pixel : "Output too small"
*>
fn void compact_pixels(char[] scanlines, char[] output, uint width, uint height, sz bytes_per_pixel)
{
	sz row_bytes = (sz)width * bytes_per_pixel;
	for (uint y = 0; y < height; y++)
	{
		output[(sz)y * row_bytes : row_bytes] = scanlines[(sz)y * (row_bytes + 1) + 1 : row_bytes];
	}
}
