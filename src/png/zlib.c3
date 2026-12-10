module image::png::zlib;
import std::bits;
import std::compression::deflate;
import std::hash::adler32;
import std::math;
import std::sort;

excuse ZLIB_HEADER_INVALID,
       ZLIB_CHECKSUM_MISMATCH,
       DECOMPRESSION_FAILED,
       COMPRESSION_FAILED;

<* Default zlib compression level (6 matches standard zlib / libpng default). *>
const int DEFAULT_LEVEL = 6;

const sz WINDOW_SIZE @private = 32768;
const sz WINDOW_MASK @private = WINDOW_SIZE - 1;
const sz HASH_BITS @private = 15;
const sz HASH_SIZE @private = 1 << HASH_BITS;
const sz HASH_MASK @private = HASH_SIZE - 1;
const uint NO_POS @private = 0xFFFF_FFFF;
const int MIN_MATCH @private = 3;
const int MAX_MATCH @private = 258;
const int TOO_FAR @private = 4096;
const sz BLOCK_TOKENS @private = 16384;

// Per-level LZ77 search parameters (index 1..9). Lazy matching activates at level 5.
const int[10] LEVEL_CHAIN @private = { 0,  4,  8, 16,  32,  32,   64, 128,  256, 1024 };
const int[10] LEVEL_GOOD  @private = { 0,  4,  4,  8,   8,   8,    8,  16,   32,   64 };
const int[10] LEVEL_NICE  @private = { 0,  8, 16, 32,  64,  64,  128, 128,  258,  258 };
const int[10] LEVEL_LAZY  @private = { 0,  0,  0,  0,   0,  16,   16,  32,   64,  258 };

const ushort[29] LEN_BASE @private = {
	3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
	35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
};
const char[29] LEN_EXTRA @private = {
	0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
	3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
};
const ushort[30] DIST_BASE @private = {
	1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
	257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
};
const char[30] DIST_EXTRA @private = {
	0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
	7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
};
const char[19] CL_ORDER @private = {
	16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15,
};

<*
 Inflate a zlib stream (RFC 1950) and verify its Adler-32 trailer.

 @param [&inout] allocator : "The allocator for the inflated bytes"
 @param [in] data : "Zlib stream bytes"

 @return "The inflated bytes, owned by `allocator`"
 @return? ZLIB_HEADER_INVALID, DECOMPRESSION_FAILED, ZLIB_CHECKSUM_MISMATCH
*>
fn char[]? decompress(Allocator allocator, char[] data)
{
	// 2-byte header + 4-byte trailer.
	if (data.len < 6) return ZLIB_HEADER_INVALID~;
	char cmf = data[0];
	char flg = data[1];
	if ((cmf & 0x0F) != 8) return ZLIB_HEADER_INVALID~;           // not DEFLATE
	if (((uint)cmf * 256 + flg) % 31 != 0) return ZLIB_HEADER_INVALID~;
	if (flg & 0x20) return ZLIB_HEADER_INVALID~;                   // preset dictionary

	char[] decompressed = deflate::decompress(allocator, data[2..^5]) ?? DECOMPRESSION_FAILED~!;
	if (adler32::hash(decompressed) != bitorder::read(data[^4..], UIntBE))
	{
		alloc::free(allocator, decompressed);
		return ZLIB_CHECKSUM_MISMATCH~;
	}
	return decompressed;
}

<*
 Deflate `data` into a zlib stream (RFC 1950 + RFC 1951).

 @param [&inout] allocator : "The allocator for the output stream"
 @param [in] data : "Uncompressed input bytes"
 @param level : "Deflate effort from 1 (fastest) to 9 (smallest)"
 @require level >= deflate::MIN_LEVEL && level <= deflate::MAX_LEVEL : "Compression level out of range"

 @return "The zlib stream, owned by `allocator`"
 @return? COMPRESSION_FAILED
*>
fn char[]? compress(Allocator allocator, char[] data, int level = DEFAULT_LEVEL) => @pool()
{
	// PNG IDAT chunks are bounded to 2^31 - 1 bytes, and uint positions use 0xFFFF_FFFF as sentinel.
	if (data.len >= 0x8000_0000) return COMPRESSION_FAILED~;

	sz init_cap = math::max((sz)64, data.len / 2 + 64);
	BitWriter bw;
	bw.init(tmem, init_cap);

	// 2-byte zlib header: CMF=0x78 (DEFLATE, 32K window) + FLG with matching FLEVEL.
	bw.write_byte_aligned(0x78);
	bw.write_byte_aligned(flg_for_level(level));

	if (data.len == 0)
	{
		// Final empty fixed-Huffman block: BFINAL=1, BTYPE=1, EOB=0000000.
		bw.write_bits(1, 1);
		bw.write_bits(1, 2);
		bw.write_bits(0, 7);
	}
	else if (data.len < 64)
	{
		// Avoid allocating 256 KB of LZ77 hash tables for tiny inputs.
		Token[64] tokens;
		uint[286] lit_freqs;
		uint[30] dist_freqs;
		foreach (i, b : data)
		{
			tokens[i] = { (ushort)b, 0 };
			lit_freqs[b]++;
		}
		emit_block(&bw, tokens[:data.len], lit_freqs[..], dist_freqs[..], data, true);
	}
	else
	{
		deflate_encode(&bw, data, level);
	}

	bw.align();
	char[4] trailer;
	bitorder::write(adler32::hash(data), trailer[..], UIntBE);
	bw.write_bytes_aligned(trailer[..]);

	char[] finished = bw.bytes();
	char[] result = alloc::alloc_array(allocator, char, finished.len);
	result[..] = finished[..];
	return result;
}

// RFC 1950 FLG byte for CMF=0x78 with FLEVEL matching `level` and (CMF*256+FLG) % 31 == 0.
fn char flg_for_level(int level) @private
{
	if (level <= 1) return 0x01;
	if (level <= 5) return 0x5E;
	if (level == 6) return 0x9C;
	return 0xDA;
}

struct BitWriter @private
{
	Allocator allocator;
	char[] data;
	sz len;
	ulong buffer;
	int nbits;
}

fn void BitWriter.init(&self, Allocator allocator, sz initial_cap)
{
	self.allocator = allocator;
	self.data = alloc::alloc_array(allocator, char, initial_cap);
	self.len = 0;
	self.buffer = 0;
	self.nbits = 0;
}

fn void BitWriter.grow(&self, sz extra)
{
	sz new_cap = self.data.len < 1024 ? 1024 : self.data.len;
	while (new_cap < self.len + extra)
	{
		if (new_cap > sz::max / 2)
		{
			new_cap = self.len + extra;
			break;
		}
		new_cap *= 2;
	}
	self.data = alloc::realloc_array(self.allocator, self.data.ptr, char, new_cap);
}

fn void BitWriter.write_bits(&self, uint value, int count) @inline
{
	self.buffer |= (ulong)(value & ((1u << count) - 1u)) << self.nbits;
	self.nbits += count;
	if (self.nbits >= 32)
	{
		if (self.len + 4 > self.data.len) self.grow(4);
		uint w = (uint)self.buffer;
		char* dst = &self.data[self.len];
		dst[0] = (char)w;
		dst[1] = (char)(w >> 8);
		dst[2] = (char)(w >> 16);
		dst[3] = (char)(w >> 24);
		self.len += 4;
		self.buffer >>= 32;
		self.nbits -= 32;
	}
}

fn void BitWriter.align(&self)
{
	if (self.nbits & 7) self.write_bits(0, 8 - (self.nbits & 7));
	while (self.nbits > 0)
	{
		if (self.len >= self.data.len) self.grow(1);
		self.data[self.len++] = (char)self.buffer;
		self.buffer >>= 8;
		self.nbits -= 8;
	}
}

fn void BitWriter.write_byte_aligned(&self, char b) @inline
{
	if (self.len >= self.data.len) self.grow(1);
	self.data[self.len++] = b;
}

fn void BitWriter.write_bytes_aligned(&self, char[] src)
{
	if (src.len == 0) return;
	if (self.len + src.len > self.data.len) self.grow(src.len);
	self.data[self.len:src.len] = src[..];
	self.len += src.len;
}

fn void BitWriter.write_stored(&self, char[] raw, bool final)
{
	sz pos = 0;
	do
	{
		sz n = math::min(raw.len - pos, (sz)65535);
		bool last = final && pos + n == raw.len;
		self.write_bits(last ? 1 : 0, 1);
		self.write_bits(0, 2);
		self.align();
		if (self.len + n + 4 > self.data.len) self.grow(n + 4);
		self.data[self.len++] = (char)n;
		self.data[self.len++] = (char)(n >> 8);
		self.data[self.len++] = (char)~n;
		self.data[self.len++] = (char)(~n >> 8);
		if (n > 0)
		{
			self.data[self.len:n] = raw[pos:n];
			self.len += n;
		}
		pos += n;
	}
	while (pos < raw.len);
}

fn char[] BitWriter.bytes(&self) => self.data[:self.len];

struct Token @private
{
	ushort val;   // literal 0..255 when dist == 0, or match length 3..258 when dist > 0
	ushort dist;  // 0 for literal, 1..32768 for match
}

struct HuffCode @private
{
	ushort rcode; // bit-reversed canonical code ready for LSB-first BitWriter
	ushort len;
}

struct SymFreq @private
{
	ushort sym;
	uint freq;
}

fn bool SymFreq.less(&self, SymFreq other) => self.freq < other.freq;

struct DynamicTree @private
{
	char[286] lit_lens;
	char[30] dist_lens;
	char[19] cl_lens;
	RleToken[316] rle;
	sz hlit;
	sz hdist;
	sz hclen;
	sz rle_cnt;
	sz total_bits;
}

struct RleToken @private
{
	char sym;
	char extra;
}

fn int len_code_of(uint len) @private @inline
{
	if (len == 258) return 28;
	if (len <= 10) return (int)(len - 3);
	uint n = len - 3;
	int msb = 31 - n.clz();
	return ((msb - 1) << 2) + (int)((n >> (msb - 2)) & 3);
}

fn int dist_code_of(uint dist) @private @inline
{
	if (dist <= 4) return (int)(dist - 1);
	uint n = dist - 1;
	int msb = 31 - n.clz();
	return (msb << 1) + (int)((n >> (msb - 1)) & 1);
}

fn uint hash3(char[] data, sz pos) @private @inline
{
	uint v = (uint)data[pos] | ((uint)data[pos + 1] << 8) | ((uint)data[pos + 2] << 16);
	return (v * 0x1E35_A7BDu) >> (32 - HASH_BITS);
}

fn void gen_canonical_codes(HuffCode[] codes, char[] lens) @private
{
	ushort[16] bl_count;
	foreach (l : lens)
	{
		if (l > 0) bl_count[l]++;
	}
	ushort[16] next_code;
	ushort code = 0;
	for (int bits = 1; bits <= 15; bits++)
	{
		code = (code + bl_count[bits - 1]) << 1;
		next_code[bits] = code;
	}
	foreach (i, l : lens)
	{
		if (l == 0)
		{
			codes[i] = { 0, 0 };
			continue;
		}
		uint c = next_code[l]++;
		codes[i] = { (ushort)bits::reverse(c << (32 - l)), (ushort)l };
	}
}

// Length-limited optimal prefix code lengths via package-merge (all non-zero symbols <= max_bits).
fn void build_code_lengths(uint[] freqs, char[] out_lens, int max_bits) @private => @pool()
{
	out_lens[..] = 0;
	SymFreq[] syms = alloc::alloc_array(tmem, SymFreq, freqs.len);
	sz n = 0;
	foreach (i, f : freqs)
	{
		if (f > 0) syms[n++] = { (ushort)i, f };
	}
	if (n == 0) return;
	if (n == 1)
	{
		out_lens[syms[0].sym] = 1;
		return;
	}

	SymFreq[] active = syms[:n];
	sort::quicksort(active);

	sz max_items = 2 * n - 2;
	sz cols = max_items + 1;
	uint[] prev_w = alloc::alloc_array(tmem, uint, max_items > n ? max_items : n);
	uint[] curr_w = alloc::alloc_array(tmem, uint, max_items > n ? max_items : n);
	ushort[] leaves_in_prefix = alloc::alloc_array(tmem, ushort, (sz)max_bits * cols);

	foreach (i, s : active) prev_w[i] = s.freq;
	sz prev_cnt = n;

	for (int r = 1; r < max_bits; r++)
	{
		sz num_pairs = prev_cnt / 2;
		sz li = 0;
		sz pi = 0;
		sz out_i = 0;
		sz row_off = (sz)r * cols;
		leaves_in_prefix[row_off] = 0;
		while (out_i < max_items && (li < n || pi < num_pairs))
		{
			if (li < n && (pi >= num_pairs || active[li].freq <= prev_w[2 * pi] + prev_w[2 * pi + 1]))
			{
				curr_w[out_i++] = active[li++].freq;
			}
			else
			{
				curr_w[out_i++] = prev_w[2 * pi] + prev_w[2 * pi + 1];
				pi++;
			}
			leaves_in_prefix[row_off + out_i] = (ushort)li;
		}
		@swap(prev_w, curr_w);
		prev_cnt = out_i;
	}

	char[] lens_sorted = alloc::new_array(tmem, char, n);
	sz need = max_items;
	for (int r = max_bits - 1; r >= 1; r--)
	{
		sz k_leaves = leaves_in_prefix[(sz)r * cols + need];
		sz k_pairs = need - k_leaves;
		for (sz i = 0; i < k_leaves; i++) lens_sorted[i]++;
		need = 2 * k_pairs;
		if (need == 0) break;
	}
	for (sz i = 0; i < need; i++) lens_sorted[i]++;

	foreach (i, s : active) out_lens[s.sym] = lens_sorted[i];
}

fn sz rle_encode_lengths(char[] all_lens, RleToken[] out, uint[] cl_freqs) @private
{
	sz count_out = 0;
	for (sz i = 0; i < all_lens.len;)
	{
		char len = all_lens[i];
		sz run = 1;
		while (i + run < all_lens.len && all_lens[i + run] == len) run++;

		if (len == 0)
		{
			while (run >= 11)
			{
				sz c = math::min(run, (sz)138);
				out[count_out++] = { 18, (char)(c - 11) };
				cl_freqs[18]++;
				i += c;
				run -= c;
			}
			while (run >= 3)
			{
				sz c = math::min(run, (sz)10);
				out[count_out++] = { 17, (char)(c - 3) };
				cl_freqs[17]++;
				i += c;
				run -= c;
			}
		}
		else if (run >= 4)
		{
			out[count_out++] = { len, 0 };
			cl_freqs[len]++;
			i++;
			run--;
			while (run >= 3)
			{
				sz c = math::min(run, (sz)6);
				out[count_out++] = { 16, (char)(c - 3) };
				cl_freqs[16]++;
				i += c;
				run -= c;
			}
		}
		while (run > 0)
		{
			out[count_out++] = { len, 0 };
			cl_freqs[len]++;
			i++;
			run--;
		}
	}
	return count_out;
}

fn sz huff_data_bits(uint[] lit_freqs, char[] lit_lens, uint[] dist_freqs, char[] dist_lens) @private
{
	sz bits = 0;
	for (int s = 0; s < 257; s++) bits += (sz)lit_freqs[s] * (sz)lit_lens[s];
	for (int i = 0; i < 29; i++) bits += (sz)lit_freqs[257 + i] * ((sz)lit_lens[257 + i] + (sz)LEN_EXTRA[i]);
	for (int i = 0; i < 30; i++) bits += (sz)dist_freqs[i] * ((sz)dist_lens[i] + (sz)DIST_EXTRA[i]);
	return bits;
}

fn void build_dynamic_tree(DynamicTree* tree, uint[] lit_freqs, uint[] dist_freqs, bool has_dists) @private
{
	build_code_lengths(lit_freqs, tree.lit_lens[..], 15);
	tree.dist_lens = {};
	if (has_dists)
	{
		build_code_lengths(dist_freqs, tree.dist_lens[..], 15);
	}
	else
	{
		tree.dist_lens[0] = 1;
	}

	sz hlit = 286;
	while (hlit > 257 && tree.lit_lens[hlit - 1] == 0) hlit--;
	sz hdist = 30;
	while (hdist > 1 && tree.dist_lens[hdist - 1] == 0) hdist--;
	tree.hlit = hlit;
	tree.hdist = hdist;

	char[316] all_lens;
	all_lens[:hlit] = tree.lit_lens[:hlit];
	all_lens[hlit:hdist] = tree.dist_lens[:hdist];

	uint[19] cl_freqs;
	tree.rle_cnt = rle_encode_lengths(all_lens[:hlit + hdist], tree.rle[..], cl_freqs[..]);
	build_code_lengths(cl_freqs[..], tree.cl_lens[..], 7);
	sz hclen = 19;
	while (hclen > 4 && tree.cl_lens[CL_ORDER[hclen - 1]] == 0) hclen--;
	tree.hclen = hclen;

	sz bits = 3 + 5 + 5 + 4 + hclen * 3;
	for (int s = 0; s < 19; s++)
	{
		sz extra = 0;
		if (s == 16) extra = 2;
		if (s == 17) extra = 3;
		if (s == 18) extra = 7;
		bits += (sz)cl_freqs[s] * ((sz)tree.cl_lens[s] + extra);
	}
	bits += huff_data_bits(lit_freqs, tree.lit_lens[..], dist_freqs, tree.dist_lens[..]);
	tree.total_bits = bits;
}

fn void write_dynamic_header(BitWriter* bw, DynamicTree* tree, bool final) @private
{
	HuffCode[19] cl_codes;
	gen_canonical_codes(cl_codes[..], tree.cl_lens[..]);

	bw.write_bits(final ? 1 : 0, 1);
	bw.write_bits(2, 2);
	bw.write_bits((uint)(tree.hlit - 257), 5);
	bw.write_bits((uint)(tree.hdist - 1), 5);
	bw.write_bits((uint)(tree.hclen - 4), 4);
	for (sz i = 0; i < tree.hclen; i++) bw.write_bits(tree.cl_lens[CL_ORDER[i]], 3);

	foreach (rt : tree.rle[:tree.rle_cnt])
	{
		HuffCode c = cl_codes[rt.sym];
		bw.write_bits(c.rcode, c.len);
		switch (rt.sym)
		{
			case 16: bw.write_bits(rt.extra, 2);
			case 17: bw.write_bits(rt.extra, 3);
			case 18: bw.write_bits(rt.extra, 7);
		}
	}
}

fn void write_tokens(BitWriter* bw, Token[] tokens, HuffCode[] lit_codes, HuffCode[] dist_codes) @private
{
	foreach (t : tokens)
	{
		if (t.dist == 0)
		{
			HuffCode c = lit_codes[t.val];
			bw.write_bits(c.rcode, c.len);
			continue;
		}
		int li = len_code_of(t.val);
		HuffCode lc = lit_codes[257 + li];
		int leb = LEN_EXTRA[li];
		bw.write_bits((uint)lc.rcode | (((uint)t.val - LEN_BASE[li]) << lc.len), lc.len + leb);
		int di = dist_code_of(t.dist);
		HuffCode dc = dist_codes[di];
		int deb = DIST_EXTRA[di];
		bw.write_bits((uint)dc.rcode | (((uint)t.dist - DIST_BASE[di]) << dc.len), dc.len + deb);
	}
	HuffCode eob = lit_codes[256];
	bw.write_bits(eob.rcode, eob.len);
}

fn void emit_block(
	BitWriter* bw,
	Token[] tokens,
	uint[] lit_freqs,
	uint[] dist_freqs,
	char[] raw_block,
	bool final
) @private
{
	lit_freqs[256] = 1;

	// Fixed Huffman exact cost.
	char[288] fixed_lit_lens;
	for (int i = 0; i <= 143; i++) fixed_lit_lens[i] = 8;
	for (int i = 144; i <= 255; i++) fixed_lit_lens[i] = 9;
	for (int i = 256; i <= 279; i++) fixed_lit_lens[i] = 7;
	for (int i = 280; i <= 287; i++) fixed_lit_lens[i] = 8;
	char[30] fixed_dist_lens;
	fixed_dist_lens[..] = 5;
	sz fixed_bits = 3 + huff_data_bits(lit_freqs, fixed_lit_lens[:286], dist_freqs, fixed_dist_lens[..]);

	// Stored block exact cost.
	sz pad_bits = (sz)((8 - ((bw.nbits + 3) & 7)) & 7);
	sz stored_chunks = raw_block.len == 0 ? 1 : (raw_block.len + 65534) / 65535;
	sz stored_bits = 3 + pad_bits + stored_chunks * 32 + (stored_chunks - 1) * 8 + raw_block.len * 8;

	// Dynamic Huffman (LZ77 tokens).
	bool has_dists = false;
	foreach (f : dist_freqs)
	{
		if (f > 0) { has_dists = true; break; }
	}
	DynamicTree dyn_tree;
	build_dynamic_tree(&dyn_tree, lit_freqs, dist_freqs, has_dists);

	// On noisy filtered scanline blocks, pure Huffman literals often beat short LZ77 matches.
	// Pure Huffman requires >= 1 bit per input byte, so skip when LZ77 already beats that bound.
	DynamicTree huff_tree;
	bool use_huff_only = false;
	sz best_dyn_bits = dyn_tree.total_bits;
	if (has_dists && raw_block.len > 0 && best_dyn_bits > raw_block.len)
	{
		uint[286] raw_lit_freqs;
		foreach (b : raw_block) raw_lit_freqs[b]++;
		raw_lit_freqs[256] = 1;
		uint[30] zero_dist_freqs;
		build_dynamic_tree(&huff_tree, raw_lit_freqs[..], zero_dist_freqs[..], false);
		if (huff_tree.total_bits < best_dyn_bits)
		{
			best_dyn_bits = huff_tree.total_bits;
			use_huff_only = true;
		}
	}

	if (stored_bits <= best_dyn_bits && stored_bits <= fixed_bits)
	{
		bw.write_stored(raw_block, final);
		return;
	}

	if (fixed_bits <= best_dyn_bits)
	{
		HuffCode[288] flit_codes;
		gen_canonical_codes(flit_codes[..], fixed_lit_lens[..]);
		HuffCode[30] fdist_codes;
		for (int i = 0; i < 30; i++) fdist_codes[i] = { (ushort)bits::reverse((uint)i << 27), 5 };

		bw.write_bits(final ? 1 : 0, 1);
		bw.write_bits(1, 2);
		write_tokens(bw, tokens, flit_codes[:286], fdist_codes[..]);
		return;
	}

	if (use_huff_only)
	{
		write_dynamic_header(bw, &huff_tree, final);
		HuffCode[286] lit_codes;
		gen_canonical_codes(lit_codes[..], huff_tree.lit_lens[..]);
		foreach (b : raw_block)
		{
			HuffCode c = lit_codes[b];
			bw.write_bits(c.rcode, c.len);
		}
		HuffCode eob = lit_codes[256];
		bw.write_bits(eob.rcode, eob.len);
		return;
	}

	write_dynamic_header(bw, &dyn_tree, final);
	HuffCode[286] lit_codes;
	gen_canonical_codes(lit_codes[..], dyn_tree.lit_lens[..]);
	HuffCode[30] dist_codes;
	gen_canonical_codes(dist_codes[..], dyn_tree.dist_lens[..]);
	write_tokens(bw, tokens, lit_codes[..], dist_codes[..]);
}

fn void find_match(
	char[] data,
	uint[] prev,
	uint match_head,
	sz pos,
	int floor_len,
	int max_chain,
	int good_match,
	int nice_match,
	int* out_len,
	int* out_dist
) @private
{
	sz max_len = math::min((sz)MAX_MATCH, data.len - pos);
	if (max_len < MIN_MATCH || floor_len >= (int)max_len)
	{
		*out_len = 0;
		*out_dist = 0;
		return;
	}

	int chain = max_chain;
	if (floor_len >= good_match) chain >>= 2;
	int best_len = floor_len >= MIN_MATCH ? floor_len : MIN_MATCH - 1;
	int best_dist = 0;
	int limit = nice_match < (int)max_len ? nice_match : (int)max_len;

	ushort scan_start = mem::load((ushort*)&data[pos], 1);
	char scan_end = data[pos + best_len];
	char scan_end1 = data[pos + best_len - 1];

	uint curr = match_head;
	int steps = 0;
	// Keeping distance < WINDOW_SIZE ensures `prev[curr & WINDOW_MASK]` was never overwritten since `curr`.
	while (curr != NO_POS && pos - (sz)curr < WINDOW_SIZE && steps < chain)
	{
		steps++;
		sz c = (sz)curr;
		if (data[c + best_len] == scan_end &&
			data[c + best_len - 1] == scan_end1 &&
			mem::load((ushort*)&data[c], 1) == scan_start)
		{
			sz m = 2;
			while (m + 8 <= max_len &&
				mem::load((ulong*)&data[c + m], 1) == mem::load((ulong*)&data[pos + m], 1))
			{
				m += 8;
			}
			while (m < max_len && data[c + m] == data[pos + m]) m++;

			int dist = (int)(pos - c);
			if ((int)m > best_len && ((int)m > MIN_MATCH || dist <= TOO_FAR))
			{
				best_len = (int)m;
				best_dist = dist;
				if (best_len >= limit) break;
				if (best_len >= good_match && chain > (max_chain >> 2)) chain = max_chain >> 2;
				scan_end = data[pos + best_len];
				scan_end1 = data[pos + best_len - 1];
			}
		}
		curr = prev[c & WINDOW_MASK];
	}

	if (best_dist == 0)
	{
		*out_len = 0;
		*out_dist = 0;
		return;
	}
	*out_len = best_len;
	*out_dist = best_dist;
}

fn void deflate_encode(BitWriter* bw, char[] data, int level) @private => @pool()
{
	uint[] head = alloc::alloc_array(tmem, uint, HASH_SIZE);
	head[..] = NO_POS;
	uint[] prev = alloc::alloc_array(tmem, uint, WINDOW_SIZE);
	Token[] tokens = alloc::alloc_array(tmem, Token, BLOCK_TOKENS + 2);

	int max_chain = LEVEL_CHAIN[level];
	int good_match = LEVEL_GOOD[level];
	int nice_match = LEVEL_NICE[level];
	int max_lazy = LEVEL_LAZY[level];

	uint[286] lit_freqs;
	uint[30] dist_freqs;
	sz tcount = 0;
	sz block_start = 0;
	sz block_bytes = 0;

	bool pending = false;
	int prev_len = 0;
	int prev_dist = 0;
	sz pos = 0;

	while (pos < data.len)
	{
		int best_len = 0;
		int best_dist = 0;

		if (pos + 2 < data.len)
		{
			uint h = hash3(data, pos);
			uint match_head = head[h];
			head[h] = (uint)pos;
			prev[pos & WINDOW_MASK] = match_head;

			if (!pending || prev_len < max_lazy)
			{
				int floor_len = (pending && prev_len >= MIN_MATCH) ? prev_len : 0;
				find_match(data, prev, match_head, pos, floor_len, max_chain, good_match, nice_match, &best_len, &best_dist);
			}
		}

		int m_len = 0;
		int m_dist = 0;
		sz lit_pos = sz::max;
		sz next_pos = pos + 1;

		if (max_lazy == 0)
		{
			if (best_len >= MIN_MATCH)
			{
				m_len = best_len;
				m_dist = best_dist;
				next_pos = pos + (sz)best_len;
			}
			else
			{
				lit_pos = pos;
			}
		}
		else if (pending)
		{
			if (best_len > prev_len)
			{
				lit_pos = pos - 1;
				prev_len = best_len;
				prev_dist = best_dist;
			}
			else if (prev_len >= MIN_MATCH)
			{
				m_len = prev_len;
				m_dist = prev_dist;
				next_pos = pos - 1 + (sz)prev_len;
				pending = false;
				prev_len = 0;
				prev_dist = 0;
			}
			else
			{
				lit_pos = pos - 1;
				prev_len = best_len;
				prev_dist = best_dist;
			}
		}
		else if (best_len >= max_lazy)
		{
			m_len = best_len;
			m_dist = best_dist;
			next_pos = pos + (sz)best_len;
		}
		else
		{
			pending = true;
			prev_len = best_len;
			prev_dist = best_dist;
		}

		if (lit_pos != sz::max)
		{
			char lit = data[lit_pos];
			lit_freqs[lit]++;
			tokens[tcount++] = { (ushort)lit, 0 };
			block_bytes++;
		}
		if (m_len > 0)
		{
			lit_freqs[257 + len_code_of((uint)m_len)]++;
			dist_freqs[dist_code_of((uint)m_dist)]++;
			tokens[tcount++] = { (ushort)m_len, (ushort)m_dist };
			block_bytes += (sz)m_len;
		}

		// Insert positions skipped by a match into the hash chains (pos itself is already inserted).
		for (sz q = pos + 1; q < next_pos; q++)
		{
			if (q + 2 < data.len)
			{
				uint h = hash3(data, q);
				prev[q & WINDOW_MASK] = head[h];
				head[h] = (uint)q;
			}
		}
		pos = next_pos;

		if (tcount >= BLOCK_TOKENS)
		{
			bool at_end = pos >= data.len && !pending;
			emit_block(bw, tokens[:tcount], lit_freqs[..], dist_freqs[..], data[block_start:block_bytes], at_end);
			block_start += block_bytes;
			block_bytes = 0;
			tcount = 0;
			lit_freqs = {};
			dist_freqs = {};
			if (at_end) return;
		}
	}

	if (pending)
	{
		if (prev_len >= MIN_MATCH)
		{
			lit_freqs[257 + len_code_of((uint)prev_len)]++;
			dist_freqs[dist_code_of((uint)prev_dist)]++;
			tokens[tcount++] = { (ushort)prev_len, (ushort)prev_dist };
			block_bytes += (sz)prev_len;
		}
		else
		{
			char lit = data[pos - 1];
			lit_freqs[lit]++;
			tokens[tcount++] = { (ushort)lit, 0 };
			block_bytes++;
		}
	}

	emit_block(bw, tokens[:tcount], lit_freqs[..], dist_freqs[..], data[block_start:block_bytes], true);
}
