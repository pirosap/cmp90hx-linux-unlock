// bar1_span_test.cu -- BAR1 peer span test for dual CMP 90HX (llm2)
//
// The existing proof's SM peer test moves only 16 KiB, which proves the
// P2P path is open but says nothing about the rest of the aperture.
// BAR1 on these cards is 16 GiB (Resizable BAR; the driver resizes it
// at load), so in principle the whole peer VRAM (10 GiB) should be
// reachable. This test checks that: pattern blocks are written through
// the peer mapping at a fixed stride across a large span (phase 1),
// then read back through the same mapping and verified (phase 2).
// Two phases matter: a hole in the window fails the verify, and two
// offsets aliasing to the same physical location corrupt each other's
// offset-derived pattern, which also fails the verify.
//
// Build:  nvcc -O2 -arch=sm_86 -o bar1_span_test bar1_span_test.cu
// Run:    ./bar1_span_test [span GiB, default 9]

#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cuda_runtime.h>

#define CHECK(x) do { cudaError_t e_ = (x); if (e_ != cudaSuccess) { \
  printf("CUDA error %s at %s:%d\n", cudaGetErrorString(e_), __FILE__, __LINE__); \
  exit(1); } } while (0)

__device__ __forceinline__ uint32_t pat(uint64_t off, uint32_t i) {
  return 0x9E3779B9u ^ (uint32_t)(off >> 2) ^ (i * 2654435761u);
}

__global__ void write_block(uint32_t* base, uint64_t off, uint32_t words) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < words) base[(off >> 2) + i] = pat(off, i);
}

__global__ void verify_block(const uint32_t* base, uint64_t off, uint32_t words,
                             unsigned long long* bad) {
  uint32_t i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < words && base[(off >> 2) + i] != pat(off, i)) atomicAdd(bad, 1ULL);
}

int main(int argc, char** argv) {
  double gib = (argc > 1) ? atof(argv[1]) : 9.0;
  const uint64_t STRIDE = 64ull << 20;   // one block every 64 MiB
  const uint32_t BLOCK  = 64u << 10;     // 64 KiB per block
  const uint32_t WORDS  = BLOCK / 4;
  uint64_t span = (uint64_t)(gib * (double)(1ull << 30));
  span &= ~(STRIDE - 1);                 // round down to whole strides
  if (span < STRIDE) { printf("span too small\n"); return 1; }

  int ndev = 0; CHECK(cudaGetDeviceCount(&ndev));
  if (ndev < 2) { printf("need 2 GPUs, found %d\n", ndev); return 1; }

  uint32_t* buf[2] = {nullptr, nullptr};
  for (int d = 0; d < 2; d++) {
    CHECK(cudaSetDevice(d));
    size_t freeB = 0, totB = 0; CHECK(cudaMemGetInfo(&freeB, &totB));
    printf("GPU %d: free %zu MiB / total %zu MiB\n", d, freeB >> 20, totB >> 20);
    if ((uint64_t)freeB < span + (256ull << 20)) {
      printf("GPU %d: not enough free VRAM for a %.1f GiB span\n", d, gib);
      return 1;
    }
    CHECK(cudaMalloc(&buf[d], span));
  }
  for (int s = 0; s < 2; s++) {
    int can = 0; CHECK(cudaDeviceCanAccessPeer(&can, s, 1 - s));
    printf("peer access %d -> %d: %s\n", s, 1 - s, can ? "supported" : "NOT supported");
    if (!can) return 1;
    CHECK(cudaSetDevice(s));
    cudaError_t e = cudaDeviceEnablePeerAccess(1 - s, 0);
    if (e != cudaErrorPeerAccessAlreadyEnabled) CHECK(e);
    cudaGetLastError();
  }

  const int blocks = 256, threads = 256;   // 65,536 threads >= WORDS (16,384)
  int allpass = 1;

  for (int s = 0; s < 2; s++) {
    const int d = 1 - s;
    CHECK(cudaSetDevice(s));
    const uint64_t nblk = span / STRIDE;

    // phase 1: write every strided block, plus the final block of the span
    for (uint64_t b = 0; b < nblk; b++)
      write_block<<<blocks, threads>>>(buf[d], b * STRIDE, WORDS);
    write_block<<<blocks, threads>>>(buf[d], span - BLOCK, WORDS);
    CHECK(cudaDeviceSynchronize());
    CHECK(cudaGetLastError());

    // phase 2: read back through the peer mapping and verify
    unsigned long long* d_bad = nullptr;
    CHECK(cudaMalloc(&d_bad, sizeof(unsigned long long)));
    CHECK(cudaMemset(d_bad, 0, sizeof(unsigned long long)));
    for (uint64_t b = 0; b < nblk; b++)
      verify_block<<<blocks, threads>>>(buf[d], b * STRIDE, WORDS, d_bad);
    verify_block<<<blocks, threads>>>(buf[d], span - BLOCK, WORDS, d_bad);
    CHECK(cudaDeviceSynchronize());
    CHECK(cudaGetLastError());
    unsigned long long bad = 0;
    CHECK(cudaMemcpy(&bad, d_bad, sizeof(bad), cudaMemcpyDeviceToHost));
    CHECK(cudaFree(d_bad));

    if (bad == 0) {
      printf("BAR1_SPAN_PEER_PASS GPU%d -> GPU%d: %llu blocks, %llu bytes verified over a %.1f GiB span\n",
             s, d, (unsigned long long)(nblk + 1),
             (unsigned long long)((nblk + 1) * (uint64_t)BLOCK),
             (double)span / (double)(1ull << 30));
    } else {
      printf("BAR1_SPAN_PEER_FAIL GPU%d -> GPU%d: %llu mismatched words\n",
             s, d, bad);
      allpass = 0;
    }
  }

  printf(allpass ? "BAR1_SPAN_PEER_ALL_PASS\n" : "BAR1_SPAN_PEER_SOME_FAIL\n");
  return allpass ? 0 : 2;
}
