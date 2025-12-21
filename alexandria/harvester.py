# Foundry/harvester.py
"""
Alexandria Protocol: Sprint 2 - The Harvester
Target Hardware: Apple M3 (8GB RAM)
Constraint: Network Bandwidth & RAM < 500MB

The Mission: Extract specific CSVs from massive S3 ZIP archives 
without downloading the archive.

The Method: "Double-Tap" Acquisition.
- Tap 1 (Reconnaissance): Fetch last 65KB of ZIP to parse Central Directory
- Tap 2 (Extraction): Stream only the compressed bytes, decompress on-the-fly
"""

import requests
import struct
import zlib
import io
from typing import Generator, Optional, Tuple


class BytesStreamAdapter:
    """
    Polars Adapter: Wraps a generator yielding bytes into a BytesIO object.
    Polars requires seekability, so we buffer the stream.
    
    Memory Note: This buffers the decompressed CSV (~30-50MB for monthly data).
    Still far better than downloading the full ZIP archive.
    """
    def __init__(self, generator: Generator[bytes, None, None]):
        # Materialize stream to buffer (required for Polars seek)
        content = b"".join(generator)
        self._buffer = io.BytesIO(content)
    
    def read(self, size: Optional[int] = None) -> bytes:
        return self._buffer.read(size)
    
    def seek(self, offset: int, whence: int = 0) -> int:
        return self._buffer.seek(offset, whence)
    
    def tell(self) -> int:
        return self._buffer.tell()


class SniperDownloader:
    """
    Implements the 'Double-Tap' acquisition strategy.
    1. Reconnaissance: Fetch ZIP tail to map internal offsets.
    2. Precision Extraction: Stream specific compressed bytes.
    """
    
    # End of Central Directory signature (0x06054b50)
    EOCD_SIGNATURE = b'\x50\x4b\x05\x06'

    def __init__(self):
        self.session = requests.Session()

    def fetch_zip_metadata(self, url: str, target_filename: str) -> Tuple[int, int]:
        """
        Performs the 'Reconnaissance' phase.
        Returns (relative_offset, compressed_size) of the target file.
        """
        print(f"[SNIPER] Acquiring target coordinates for {target_filename}...")
        
        # 1. HEAD Request: Get File Size
        head_resp = self.session.head(url)
        file_size = int(head_resp.headers.get('Content-Length', 0))
        if file_size == 0:
            raise ValueError("Could not determine file size.")

        # 2. Tail-First Fetch: Last 65KB (Max EOCD size + comment)
        tail_size = 65536
        start_byte = max(0, file_size - tail_size)
        headers = {"Range": f"bytes={start_byte}-{file_size}"}
        
        resp = self.session.get(url, headers=headers)
        if resp.status_code != 206:
            raise RuntimeError("Server does not support Range requests.")
            
        data = resp.content
        
        # 3. Binary Parsing: Find EOCD (search from right to left)
        eocd_idx = data.rfind(self.EOCD_SIGNATURE)
        if eocd_idx == -1:
            raise ValueError("EOCD signature not found in tail.")
            
        # Unpack EOCD to find start of Central Directory (CD)
        eocd_record = data[eocd_idx:]
        cd_start_offset = struct.unpack('<I', eocd_record[16:20])[0]
        
        # 4. Fetch Central Directory (if not fully in tail)
        if cd_start_offset < start_byte:
            # Fetch just the CD (Double-Tap Part 1.5)
            cd_size = struct.unpack('<I', eocd_record[12:16])[0]
            cd_headers = {"Range": f"bytes={cd_start_offset}-{cd_start_offset + cd_size}"}
            cd_data = self.session.get(url, headers=cd_headers).content
        else:
            # CD is inside our existing tail buffer
            local_offset = cd_start_offset - start_byte
            cd_data = data[local_offset:]

        # 5. Iterate Central Directory Headers (Signature: 0x02014b50)
        offset = 0
        while offset < len(cd_data):
            if cd_data[offset:offset+4] != b'\x50\x4b\x01\x02':
                break
                
            # Parse header fields
            filename_len = struct.unpack('<H', cd_data[offset+28:offset+30])[0]
            extra_len = struct.unpack('<H', cd_data[offset+30:offset+32])[0]
            comment_len = struct.unpack('<H', cd_data[offset+32:offset+34])[0]
            
            filename = cd_data[offset+46 : offset+46+filename_len].decode('utf-8')
            
            if filename == target_filename:
                compressed_size = struct.unpack('<I', cd_data[offset+20:offset+24])[0]
                local_header_offset = struct.unpack('<I', cd_data[offset+42:offset+46])[0]
                
                # Resolve actual data offset (skip Local File Header)
                return self._resolve_data_offset(url, local_header_offset, compressed_size)
                
            # Move to next record
            offset += 46 + filename_len + extra_len + comment_len

        raise FileNotFoundError(f"{target_filename} not found in archive.")

    def _resolve_data_offset(self, url: str, local_header_offset: int, compressed_size: int) -> Tuple[int, int]:
        """
        Helper: The offset in CD points to the Local Header, not the data.
        We must read the Local Header to skip variable length name/extra fields.
        """
        # Micro-fetch: first 30 bytes + name estimate (~150 bytes total)
        headers = {"Range": f"bytes={local_header_offset}-{local_header_offset+150}"}
        resp = self.session.get(url, headers=headers)
        data = resp.content
        
        name_len = struct.unpack('<H', data[26:28])[0]
        extra_len = struct.unpack('<H', data[28:30])[0]
        
        data_start = local_header_offset + 30 + name_len + extra_len
        return data_start, compressed_size

    def stream_target_file(self, url: str, offset: int, size: int) -> Generator[bytes, None, None]:
        """
        The Sniper Shot: Streams and decompresses ONLY the target bytes.
        """
        print(f"[SNIPER] Streaming {size} bytes from offset {offset}...")
        
        headers = {"Range": f"bytes={offset}-{offset + size - 1}"}
        
        # CRITICAL: stream=True to prevent RAM explosion
        with self.session.get(url, headers=headers, stream=True) as resp:
            if resp.status_code != 206:
                raise RuntimeError("Failed to open stream.")
                
            # Raw Deflate Decompressor (wbits=-15 for raw streams without zlib headers)
            d = zlib.decompressobj(wbits=-15)
            
            # Chunk processing (8KB)
            for chunk in resp.iter_content(chunk_size=8192):
                if chunk:
                    yield d.decompress(chunk)
            
            # Flush remaining bytes
            yield d.flush()


# --- Usage Example ---
if __name__ == "__main__":
    import polars as pl
    
    # Binance Public Data Example (S3)
    zip_url = "https://data.binance.vision/data/spot/monthly/klines/BTCUSDT/1m/BTCUSDT-1m-2023-01.zip"
    target_csv = "BTCUSDT-1m-2023-01.csv"
    
    sniper = SniperDownloader()
    
    try:
        # 1. Recon (Tap 1)
        offset, size = sniper.fetch_zip_metadata(zip_url, target_csv)
        
        # 2. Stream (Tap 2)
        stream_gen = sniper.stream_target_file(zip_url, offset, size)
        
        # 3. Adapt & Parse with Polars
        adapter = BytesStreamAdapter(stream_gen)
        
        # Binance klines have no header
        df = pl.read_csv(adapter, has_header=False)
        print(f"[SNIPER] Successfully sniped {df.height} rows without downloading ZIP!")
        print(df.head())
        
    except Exception as e:
        print(f"[SNIPER] Mission failed: {e}")
