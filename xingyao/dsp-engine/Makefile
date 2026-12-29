CXX = clang++
CXXFLAGS ?= -O2 -std=c++17 -Wall -Wextra -Wpedantic

all: test_engine

test_engine: engine.cpp test_engine.cpp engine.hpp params.hpp factory_params.hpp
	$(CXX) $(CXXFLAGS) -o $@ engine.cpp test_engine.cpp

test: test_engine
	./test_engine

factory:
	python3 gen_factory.py

clean:
	rm -f test_engine firtest_input.bin firtest_engine.bin firtest_expected.bin

.PHONY: all test factory clean
