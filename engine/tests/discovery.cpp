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

    // Connections alone do not guarantee any peer has usable data.
    Retry choked;
    assert(!choked.due(100, 0, 12, 0));
    assert(!choked.due(144, 0, 12, 0));
    assert(choked.due(145, 0, 12, 0));
    assert(!choked.due(146, 0, 12, 0));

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

    assert(protectedPeer(44,0,0));
    assert(!protectedPeer(45,0,0));
    assert(protectedPeer(149,1,0));
    assert(protectedPeer(149,0,1));
    assert(!protectedPeer(150,0,1));
    Pressure pressure;
    assert(pressure.sample(0,0,0,0,0,500)==1);
    assert(pressure.sample(950,1000,0,0,0,500)==2);
    Pressure startup;
    assert(startup.sample(0,0,71,475136,0,500)==1);
    assert(startup.sample(0,0,125,0,0,500)==4);
    assert(startup.sample(0,0,128,0,0,5000)==4);
    assert(pressure.sample(0,0,32,0,0,100)==4);
    for (int i=0;i<5;++i) assert(pressure.sample(0,0,0,0,0,500)>1);
    assert(pressure.sample(0,0,0,0,0,500)==1);
    assert(pressure.sample(0,0,0,8388608,0,500)==4);
    assert(dialBudget(50,1,499,500)==50);
    assert(dialBudget(50,4,149,500)==1);
    assert(dialBudget(50,4,147,500)==2);
    assert(dialBudget(50,4,10,500)==13);
    assert(dialBudget(0,4,499,500)==0);
    assert(attempts(0,4)==0 && attempts(1,4)==1 && attempts(50,4)==13);
    assert(!stalled.due(1510,2,8,90000));
    assert(!stalled.due(1511,2,0,0));
    assert(!stalled.due(1516,2,0,0));
    assert(!stalled.due(1531,2,0,0));  // respect prior retry cooldown
    assert(stalled.due(1629,2,0,0));
}
