#include "callback_host.hpp"
#include "soundq_transport.hpp"
#include <array>
#include <atomic>
#include <cassert>
#include <chrono>
#include <cmath>
#include <iostream>
#include <string>
#include <thread>

using namespace soundq::nativeengine;
using namespace soundq::transport;
extern std::atomic<int> testDecoders;
extern std::atomic<bool> testHoldRead,testReadEntered;
std::atomic<bool> joining{false};
namespace soundq::nativeengine::test {void workerJoin() noexcept {if(testHoldRead.load())joining=true;}}
namespace soundq::transport::test { extern std::atomic<unsigned> holdStage, reachedStage; }
struct Controlled final:Output {
    Callbacks* cb=nullptr;
    bool open(Callbacks& c,uint32_t& rate)override{cb=&c;rate=48000;return true;}
    bool start()override{return true;}bool stopClose()override{return true;}
    int32_t xRuns()const noexcept override{return 0;}
    std::array<float,512> render(uint32_t n=256){std::array<float,512> pcm{};cb->render(pcm.data(),n);return pcm;}
};
std::string deck(const std::string& s,int index) {
    auto at=s.find("\"decks\":[")+9;
    for(int i=0;i<index;++i)at=s.find('}',at)+2;
    return s.substr(at,s.find('}',at)-at+1);
}
uint64_t field(const std::string& json, const std::string& name) {
    const auto key = '"' + name + "\":";
    const auto at = json.find(key); assert(at != std::string::npos);
    return std::stoull(json.substr(at + key.size()));
}
template<class Test>void wait(Test test) {
    const auto end=std::chrono::steady_clock::now()+std::chrono::seconds(8);
    while(!test()){assert(std::chrono::steady_clock::now()<end);std::this_thread::yield();}
}
void exactCore() {
    Engine e(48000);std::array<float,128> a{},b{};
    for(unsigned i=0;i<64;++i){a[2*i]=float(i+1)/256;b[2*i+1]=float(i+2)/256;}
    PcmWindow aw{},bw{};aw.count=bw.count=1;aw.pages[0]={a.data(),0,64};bw.pages[0]={b.data(),0,64};
    assert(e.assignPaged(0,1,1,{64,48000,11},aw));assert(e.assignPaged(1,2,2,{64,48000,12},bw));
    std::array<float,128> pcm{};e.render(pcm.data(),1);
    assert(e.crossfade(3,0,1,1,2,32));assert(!e.crossfade(4,0,9,1,2,32));
    assert(e.submit({Operation::Play,0,5,1}));e.render(pcm.data(),40);
    for(unsigned f=0;f<40;++f){const auto phase=std::max(0.,double(f)-32)/32*1.57079632679489661923;
        assert(std::abs(pcm[2*f]-a[2*f]*std::cos(phase))<1e-7);
        assert(std::abs(pcm[2*f+1]-(f<32?0:b[2*(f-32)+1]*std::sin(phase)))<1e-7);}
    Snapshot before;assert(e.snapshot(before));assert(before.decks[1].sourceFrame==8);
    // Revoke one side's residency mid-fade: silence/hold BOTH, no false EOF.
    PcmWindow absent{};assert(e.publishWindow(1,6,2,absent));e.render(pcm.data(),8);
    for(unsigned i=0;i<16;++i)assert(pcm[i]==0);
    Snapshot held;assert(e.snapshot(held));assert(held.decks[0].sourceFrame==before.decks[0].sourceFrame&&held.decks[1].sourceFrame==8);
    assert(held.decks[0].eofCount==0&&held.decks[1].eofCount==0);
    assert(e.publishWindow(1,7,2,bw));assert(e.submit({Operation::Pause,1,8,2}));e.render(pcm.data(),1);
    assert(e.snapshot(held));assert(!held.decks[0].playing&&!held.decks[1].playing);
    assert(e.submit({Operation::Play,1,9,2}));e.render(pcm.data(),24);
    assert(e.snapshot(held));assert(held.decks[0].eofCount==1&&held.decks[1].sourceFrame==32);
    // Cancel keeping incoming. Other is stopped; gain is unity on same cursor.
    assert(e.crossfade(10,1,2,0,1,0));e.render(pcm.data(),1);
    assert(std::abs(pcm[1]-b[65])<1e-7);assert(e.completedStructuralSequence()>=10);
    assert(e.submit({Operation::Pause,1,11,2}));
    assert(e.submit({Operation::Seek,1,12,2,0,{},9.5}));
    assert(e.submit({Operation::SetRate,1,13,2,0,{},1.5}));
    e.render(pcm.data(),1);
    assert(e.snapshot(held));
    assert(held.decks[1].traversalRevision==13 && held.decks[1].appliedSeekSequence==12);
    assert(!held.decks[1].playing && held.decks[1].sourceFrame==9.5);
}
// Zero crossfade is a disarm, not an end-triggered cut. Measure the returned
// samples across an EOF *inside* a block, before the owner can observe it.
void parkedBoundary() {
    Engine e(48000);std::array<float,128> a{}, b{}, pcm{};
    for(unsigned i=0;i<64;++i){a[2*i]=.125f;a[2*i+1]=-.0625f;b[2*i]=-.25f;b[2*i+1]=.1875f;}
    PcmWindow aw{},bw{};aw.count=bw.count=1;aw.pages[0]={a.data(),0,64};bw.pages[0]={b.data(),0,64};
    assert(e.assignPaged(0,1,1,{64,48000,11},aw));
    assert(e.assignPaged(1,2,2,{64,48000,12},bw));
    e.render(pcm.data(),1);
    assert(e.crossfade(3,0,1,1,2,0));
    assert(e.submit({Operation::Play,0,4,1}));
    e.render(pcm.data(),48);
    Snapshot before;assert(e.snapshot(before));
    assert(before.decks[0].sourceFrame==48 && before.decks[0].eofCount==0);
    assert(before.decks[1].identity==12 && before.decks[1].sourceFrame==0 && !before.decks[1].playing);
    for(unsigned i=0;i<96;++i)assert(pcm[i]==a[i]);
    e.render(pcm.data(),32);
    for(unsigned i=0;i<32;++i)assert(pcm[i]==a[96+i]);
    for(unsigned i=32;i<64;++i)assert(pcm[i]==0);
    Snapshot ended;assert(e.snapshot(ended));
    assert(ended.decks[0].eofCount==1 && ended.decks[1].sourceFrame==0 && !ended.decks[1].playing);
    assert(e.submit({Operation::Play,1,5,2}));
    e.render(pcm.data(),32);
    for(unsigned i=0;i<64;++i)assert(pcm[i]==b[i]);
    std::cout<<"PASS parked source: 16 returned silent frames after mid-block EOF before separate Play\n";
}
// Run both deck orders: the cut cannot depend on which deck is mixed first.
void naturalBoundary(unsigned out, unsigned revocation, bool endpointSeek, bool late, bool split=false, bool pauseRestore=false) {
    const unsigned in=1-out;
    Engine e(48000);NaturalHandoffGate gate;
    std::array<float,128> a{}, b{}, pcm{};
    for(unsigned i=0;i<64;++i){a[2*i]=float(i+1)/256;a[2*i+1]=-.0625f;b[2*i]=-.25f;b[2*i+1]=float(i+1)/256;}
    PcmWindow aw{},bw{},empty{};aw.count=bw.count=1;aw.pages[0]={a.data(),0,64};bw.pages[0]={b.data(),0,64};
    assert(e.assignPaged(out,1,11,{64,48000,101},aw));
    assert(e.assignPaged(in,2,12,{64,48000,102},bw));
    assert(e.submit({Operation::Play,out,3,11}));
    e.render(pcm.data(),48);
    for(unsigned i=0;i<96;++i)assert(pcm[i]==a[i]);
    const auto token=gate.reserve(); assert(token);
    assert(e.armNaturalHandoff(4,out,11,1,in,12,2,token,gate));
    if(endpointSeek) assert(e.submit({Operation::Seek,out,5,11,0,{},64}));
    if(late) {
        // First consume the arm with playable frame-zero taps, then withdraw
        // those same-generation taps before A crosses. Refill is not a new arm.
        e.render(pcm.data(),0);
        assert(e.publishWindow(in,5,12,empty));
    }
    Snapshot atEdge{};
    if(split) {
        e.render(pcm.data(),16);
        assert(e.snapshot(atEdge));
        if(late) assert(e.publishWindow(in,6,12,bw));
        if(pauseRestore) assert(e.submit({Operation::PauseRestorePace,out,5,11,0,{},1.0}));
        e.render(pcm.data()+32,16);
    } else if(revocation) {
        soundq::transport::test::reachedStage=0;soundq::transport::test::holdStage=revocation;
        std::thread render([&]{e.render(pcm.data(),32);});
        wait([&]{return soundq::transport::test::reachedStage==revocation;});
        assert(gate.revoke(token)==(revocation==7));
        soundq::transport::test::holdStage=0;
        render.join();
    } else e.render(pcm.data(),32);
    const bool committed=(!revocation || revocation==7)&&!endpointSeek&&!late&&!pauseRestore;
    for(unsigned i=0;i<32;++i)assert(pcm[i]==(endpointSeek?0:a[96+i]));
    for(unsigned i=0;i<32;++i)assert(pcm[32+i]==(committed?b[i]:0));
    if(split) assert(!atEdge.naturalHandoff.token && atEdge.naturalHandoffPending==(late?0:token) &&
                     atEdge.decks[out].naturalEndCount==1);
    Snapshot s;assert(e.snapshot(s));
    assert(s.naturalHandoff.token==(committed?token:0));
    if(committed) assert(s.naturalHandoff.firstOutputFrame==64 && s.naturalHandoff.outgoingGeneration==11 &&
                         s.naturalHandoff.incomingGeneration==12 && s.naturalHandoff.naturalEndCount==1);
    assert(s.decks[out].naturalEndCount==(endpointSeek?0:1));
    assert(s.decks[in].sourceFrame==(committed?16:0));
    if(late&&!split)assert(e.publishWindow(in,6,12,bw));
    e.render(pcm.data(),32);assert(e.snapshot(s));
    assert(s.naturalHandoff.token==(committed?token:0));
    for(unsigned i=0;i<64;++i)assert(pcm[i]==(committed?b[32+i]:0));
}
void faultedReceipt() {
    Registry registry;
    auto output=std::make_unique<Controlled>();auto* out=output.get();
    const auto h=registry.open(std::move(output));assert(h);
    assert(registry.load(h,0,"/fake/outgoing",11,1,9998));
    assert(registry.load(h,1,"/fake/incoming-tone",12,2,0));
    wait([&]{out->render(1);const auto s=registry.state(h);
        return deck(s,0).find("\"ready\":true")!=std::string::npos && deck(s,1).find("\"ready\":true")!=std::string::npos;});
    assert(registry.control(h,1,0,0,0));
    assert(out->render(1)[0]==.125f);
    const auto armed=registry.state(h);
    const auto token=registry.reserveNaturalHandoff(h);assert(token);
    assert(registry.armNaturalHandoff(h,0,1,field(deck(armed,0),"traversalRevision"),
        1,2,field(deck(armed,1),"traversalRevision"),token));
    const auto pcm=out->render(128);
    const auto tone=[](unsigned i){return float(.125*std::sin(2*3.14159265358979323846*440*i/32000));};
    for(unsigned i=0;i<128;++i) {
        const unsigned scaled=i<95?0:2*(i-95);
        const double fraction=(scaled%3)/3.0;
        const auto expected=i<95?.125:tone(scaled/3)*(1-fraction)+tone(scaled/3+1)*fraction;
        assert(std::abs(pcm[2*i]-expected)<1e-6 && std::abs(pcm[2*i+1]-expected)<1e-6);
    }
    out->cb->outputError(-899); // no healthy readback of the cut
    const auto faulty=registry.state(h);
    assert(faulty.find("\"error\":-899")!=std::string::npos);
    assert(field(faulty,"naturalHandoffToken")==token && field(faulty,"naturalHandoffEndCount")==1);
    assert(field(faulty,"naturalHandoffFrom")==1 && field(faulty,"naturalHandoffTo")==2);
    assert(field(deck(faulty,0),"naturalEndCount")==0 && field(deck(faulty,0),"eofCount")==1);
    const auto cursor=field(deck(faulty,1),"sourceFrame");assert(cursor==22);
    assert(registry.revokeNaturalHandoff(h,token));
    assert(registry.recoverOutput(h)==OutputRecovery::Reset);
    const auto reopened=registry.state(h);
    assert(field(reopened,"naturalHandoffToken")==token && field(deck(reopened,1),"sourceFrame")==cursor);
    assert(out->render(1)[0]==0); // Recover is paused; only a fresh Play may resume.
    assert(registry.control(h,1,1,0,0));
    const auto resumed=out->render(1);
    assert(std::abs(resumed[0]-tone(22))<1e-6 && std::abs(resumed[1]-tone(22))<1e-6);
    assert(registry.close(h));assert(testDecoders==0);
    std::cout<<"PASS fault-first committed cut: returned stereo, raw receipt survives, exact paused cursor and explicit incoming Play\n";
}

int main() {
    naturalBoundary(0,0,false,false);naturalBoundary(1,0,false,false);
    naturalBoundary(1,0,false,false,true);
    naturalBoundary(1,0,false,false,true,true);
    naturalBoundary(0,1,false,false);naturalBoundary(0,6,false,false);naturalBoundary(1,7,false,false);
    naturalBoundary(0,0,true,false);naturalBoundary(0,0,false,true);
    naturalBoundary(1,0,false,true,true);
    std::cout<<"PASS natural cut: exact returned stereo, both slot orders, block edge, revocation before/after commit, late readiness and endpoint seek\n";
    faultedReceipt();exactCore();parkedBoundary();Registry registry;auto output=std::make_unique<Controlled>();auto* out=output.get();const auto h=registry.open(std::move(output));assert(h);
    assert(registry.load(h,0,"/fake/outgoing",11,1,6000));
    wait([&]{out->render(1);return deck(registry.state(h),0).find("\"ready\":true")!=std::string::npos;});
    const auto loaded = deck(registry.state(h),0);
    const auto initial = field(loaded,"initialSeekSequence");
    assert(initial > 0 && field(loaded,"appliedSeekSequence") == initial && field(loaded,"positionMs") == 6000);
    assert(registry.seek(h,0,2,6200) == 0); // wrong generation
    const auto seek = registry.seek(h,0,1,6200);
    assert(seek > initial);
    const auto beforeSeek = deck(registry.state(h),0); // no callback since admission
    assert(field(beforeSeek,"appliedSeekSequence") == initial && field(beforeSeek,"positionMs") == 6000);
    wait([&]{out->render(1);return deck(registry.state(h),0).find("\"ready\":true")!=std::string::npos;});
    const auto applied = deck(registry.state(h),0);
    assert(field(applied,"appliedSeekSequence") == seek && field(applied,"initialSeekSequence") == initial);
    assert(field(applied,"positionMs") == 6200 && applied.find("\"playing\":false") != std::string::npos);
    assert(registry.control(h,1,0,0,0));auto audible=out->render();assert(audible[0]==.125f);
    // Actual second WorkerDeck decoder read held across its own retirement.
    testReadEntered=false;testHoldRead=true;
    assert(registry.load(h,1,"/fake/incoming",12,2,0));registry.state(h);
    wait([&]{return testReadEntered.load();});assert(testDecoders==2);
    assert(registry.control(h,8,1,0,0));std::atomic<bool> settled{false};
    std::thread cleanup([&]{registry.state(h);settled=true;});
    wait([&]{return joining.load();});assert(!settled.load());assert(testDecoders==2);
    audible=out->render();assert(audible[0]==.125f); // existing output continues; no second player
    testHoldRead=false;cleanup.join();assert(settled&&testDecoders==1);
    assert(deck(registry.state(h),1).find("\"identity\":0")!=std::string::npos);
    assert(registry.load(h,1,"/fake/incoming",13,3,0));
    wait([&]{const bool ready=deck(registry.state(h),1).find("\"ready\":true")!=std::string::npos;
        const auto frame = out->render(1);assert(frame[0]==.125f && frame[1]==.125f);return ready;});
    const auto parked = deck(registry.state(h),1);
    assert(field(parked,"identity")==13 && field(parked,"generation")==3 && field(parked,"positionMs")==0);
    assert(parked.find("\"playing\":false")!=std::string::npos);
    assert(registry.crossfade(h,0,1,1,3,2000));
    for(unsigned i=0;i<1000;++i){registry.state(h);out->render();std::this_thread::sleep_for(std::chrono::microseconds(100));}
    assert(testDecoders==2); // natural EOF or dominance cannot destroy borrowed source
    assert(registry.control(h,8,0,0,0));
    assert(deck(registry.state(h),0).find("\"identity\":11")!=std::string::npos);
    wait([&]{out->render(1);return deck(registry.state(h),0).find("\"identity\":0")!=std::string::npos;});
    assert(testDecoders==1);assert(registry.close(h));assert(testDecoders==0);
    std::cout<<"PASS ordinary pair gains, hold, pause/resume, exact EOF, decoder drain and exact initial/explicit native Seek sequences\n";
}
