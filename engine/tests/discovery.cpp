// SPDX-License-Identifier: BSD-3-Clause
// c++ -std=c++17 engine/tests/discovery.cpp -o /tmp/drift-discovery
#include "../src/discovery.hpp"
#include <cassert>

int main() {
    using namespace drift_discovery;
    Retry stalled;
    assert(!stalled.due(100, 0, 0, 0));
    assert(!stalled.due(119, 0, 0, 0));
    assert(stalled.due(120, 0, 0, 0));
    assert(!stalled.due(239, 0, 0, 0));
    assert(stalled.due(240, 0, 0, 0));
    assert(!stalled.due(479, 0, 0, 0));
    assert(stalled.due(480, 0, 0, 0));
    assert(!stalled.due(1500, 0, 0, 0));
    assert(!stalled.due(1501, 1, 0, 0));
    assert(!stalled.due(1504, 2, 0, 0));
    assert(!stalled.due(1508, 2, 0, 0));
    assert(stalled.due(1509, 2, 0, 0));

    Retry sparse;
    assert(!sparse.due(100, 0, 2, 20000));
    assert(!sparse.due(143, 0, 2, 90000));
    assert(!sparse.due(144, 0, 2, 20000));
    assert(sparse.due(189, 0, 2, 20000));
    assert(!sparse.due(390, 0, 10, 1000));

    assert(replaceIdle(95,100,90,2,100,0,0,false));
    assert(!replaceIdle(2,100,90,2,100,0,0,false));
    assert(!replaceIdle(95,100,90,0,100,0,0,false));
    assert(!replaceIdle(95,100,90,1,89,0,0,false));
    assert(!replaceIdle(95,100,90,1,100,1,0,false));
    assert(!replaceIdle(95,100,90,1,100,0,1,false));
    assert(!replaceIdle(95,100,90,1,100,0,0,true));
}
