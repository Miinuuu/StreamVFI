CXX      ?= g++
XILINX_XRT ?= /opt/xilinx/xrt
CXXFLAGS ?= -O3 -std=c++17
LDFLAGS  ?= -L$(XILINX_XRT)/lib -lxrt_coreutil -pthread

.PHONY: all clfc-test clean

all: bench_u200

bench_u200: bench_u200.cpp
	$(CXX) $(CXXFLAGS) -I$(XILINX_XRT)/include $< $(LDFLAGS) -o $@

clfc-test: bench_u200.cpp
	$(CXX) $(CXXFLAGS) -DX2_HOST_CLFC_TEST_ONLY $< -pthread -o bench_u200_clfc_test

clean:
	rm -f bench_u200 bench_u200_clfc_test
