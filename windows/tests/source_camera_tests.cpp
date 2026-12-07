#include "core/source_camera.hpp"
#include "core/data/file_io.hpp"
#include <cmath>
#include <fstream>
#include <iostream>
#include <iterator>
#include <limits>
using namespace endfield::core;
using namespace endfield::core::source;
namespace {
unsigned checks{};
void check(bool value,const char*message){++checks;if(!value)throw std::runtime_error(message);}
void close(double a,double b,double tolerance,const char*message){check(std::isfinite(a)&&std::isfinite(b)&&std::abs(a-b)<=tolerance,message);}
template<class F>void rejects(F f,const char*message){bool rejected{};try{f();}catch(const std::exception&){rejected=true;}check(rejected,message);}
void matrix(const Matrix4&a,const Json&b,double tolerance){check(b.array().size()==4,"Matrix columns");for(unsigned c=0;c<4;++c)for(unsigned r=0;r<4;++r)close(a.values[c*4+r],b.array()[c].array()[r].number(),tolerance,"Matrix equals independently exported Mac camera");}
void run(const Json&fixture){
    SourceCamera model(fixture["runtimeRoot"]);
    for(const auto&row:fixture["frames"].array()){
        const auto&v=row["viewport"].array();const Vec2 size{v[0].number(),v[1].number()};
        const auto frame=model.frame(size);const auto gpu=model.gpu(frame);
        matrix(frame.view,row["camera"]["view"],1e-10);matrix(frame.projection,row["camera"]["projection"],1e-10);matrix(frame.worldRoot,row["camera"]["worldRoot"],1e-10);
        for(unsigned i=0;i<2;++i)close(frame.layout.canvasSize[i],row["camera"]["canvasSize"].array()[i].number(),1e-8,"World canvas matches Mac float boundaries");
        matrix(gpu.projection,row["gpuCamera"]["projection"],1e-6);matrix(gpu.viewProjection,row["gpuCamera"]["viewProjection"],7e-5);matrix(gpu.viewNoTranslationProjection,row["gpuCamera"]["viewNoTranslationProjection"],1e-6);matrix(gpu.inverseView,row["gpuCamera"]["inverseView"],1e-6);
        for(unsigned i=0;i<4;++i)close(gpu.uiProjectionParameters[i],row["gpuCamera"]["uiProjectionParameters"].array()[i].number(),1e-7,"GPU near/far and Y policy match Mac source");
        const auto identity=inverseSourceMatrix(frame.view)*frame.view;for(unsigned i=0;i<16;++i)close(identity.values[i],i%5==0?1:0,1e-10,"Inverse camera roundtrip");
    }
    const auto&g=model.gyro();const Vec2 size{1920,1080};
    const auto a=g.targetEuler({0,0},size),b=g.targetEuler(size,size);
    close(a[0],-g.maxPitch,1e-7,"Pitch uses source signed max angle");close(b[1],g.maxYaw,1e-7,"Yaw uses source signed max angle");
    check(g.targetEuler({-500,-500},size)==a,"Pointer clamps outside overlay");check(g.targetEuler({0,0},size,false)==Vec3{},"Disabled pointer detection is neutral");
    const auto desktop=g.desktopTarget({0,1080},size);for(unsigned i=0;i<3;++i)close(desktop[i],a[i]*1.25,1e-9,"Desktop tilt preserves Mac intensity factor and one Y flip");
    check(g.desktopTarget({0,1080},size,0,1)==Vec3{},"Zero parallax removes tilt");
    GyroMotion motion;check(!motion.isAnimating(),"Initial gyro is idle");check(motion.retarget({0,20,0},10,.5),"Changed pointer starts the source tween");
    const auto halfway=motion.rotation(10.25);const auto expected=SourceCamera::eulerQuaternion({0,15,0});for(unsigned i=0;i<4;++i)close(halfway[i],expected[i],1e-12,"Gyro preserves OutQuad spherical interpolation");
    const auto current=motion.rotation(10.3);motion.retarget({0,-20,0},10.3,.5);for(unsigned i=0;i<4;++i)close(motion.rotation(10.3)[i],current[i],1e-12,"Retarget does not jump at interruption");
    check(!motion.retarget({0,-20,0},10.4,.5),"Same pointer does not continually restart easing");motion.finishIfNeeded(10.8);check(!motion.isAnimating(),"Gyro settles without extra polling");
    motion.retarget({5,6,0},11,.5,true);check(!motion.isAnimating(),"Reduced motion commits synchronously");
    motion.retarget({1,2,0},12,.5);const auto stopped=motion.rotation(12.1);motion.stop(12.1);check(!motion.isAnimating()&&motion.rotation(30)==stopped,"Stop retains its last sampled angle");
    rejects([&]{model.frame({0,100});},"Invalid display size rejected");rejects([&]{g.targetEuler({std::numeric_limits<double>::infinity(),0},size);},"Invalid pointer rejected");
    rejects([&]{motion.retarget({0,0,0},0,0);},"Zero gyro duration rejected");
    // Level HUD (Mac 229da501 / 39838c38): levelRotation, levelMatrix, desktopFrame(..., level),
    // GyroMotion::retargetRotation and RestingCenter::swing.
    {
        const auto authoredTilt=SourceCamera::eulerQuaternion({14,-18,3});
        const auto tiltMatrix=*quaternionMatrix(authoredTilt);
        const auto centerWorld=Matrix4::translation(12,-7,4)*tiltMatrix*Matrix4::scale(2,2,2);
        const auto level=model.levelRotation(centerWorld);
        const auto pivot=Vec3{centerWorld.values[12],centerWorld.values[13],centerWorld.values[14]};
        const auto levelMat=SourceCamera::levelMatrix(level,pivot);
        const auto levelled=model.desktopFrame(size,{0,0,0,1},{},1,levelMat);
        const auto seenCenter=levelled.view*levelled.worldRoot*centerWorld;
        // Rotational basis of view * worldRoot * centerWorld must be identity (face-on to camera).
        for(unsigned c=0;c<3;++c){
            const double len=std::sqrt(seenCenter.values[c*4+0]*seenCenter.values[c*4+0]+seenCenter.values[c*4+1]*seenCenter.values[c*4+1]+seenCenter.values[c*4+2]*seenCenter.values[c*4+2]);
            for(unsigned r=0;r<3;++r)close(seenCenter.values[c*4+r]/len,r==c?1.:0.,1e-10,"Level HUD brings the resting centre plane face-on to the camera");
        }
        // Pivot stays at the exact same position before and after applying levelMatrix.
        const auto unlevelled=model.desktopFrame(size,{0,0,0,1},{},1);
        const auto unlevelledCenter=unlevelled.view*unlevelled.worldRoot*centerWorld;
        for(unsigned r=0;r<3;++r)close(seenCenter.values[12+r],unlevelledCenter.values[12+r],1e-10,"Level HUD pivots about the centre node's origin");
        // GyroMotion::retargetRotation eases along OutQuad and snaps under Reduce Motion.
        GyroMotion lm;
        check(lm.retargetRotation(level,10,.5,false)&&lm.isAnimating(),"retargetRotation begins OutQuad easing");
        check(!lm.retargetRotation(level,10.1,.5,false),"Same target rotation does not restart easing");
        const auto mid=lm.rotation(10.25); // OutQuad(.5) = .75
        const auto expectedMid=*slerpQuaternion({0,0,0,1},level,.75);
        for(unsigned i=0;i<4;++i)close(mid[i],expectedMid[i],1e-12,"retargetRotation uses OutQuad slerp");
        lm.finishIfNeeded(10.5);check(!lm.isAnimating()&&lm.rotation(11)==level,"retargetRotation settles at target");
        check(lm.retargetRotation({0,0,0,1},12,.5,true)&&!lm.isAnimating(),"retargetRotation snaps under Reduce Motion");
        // RestingCenter::swing computes share and parent-space undo (parent^-1 x turn^-1 x parent).
        SourceCamera::RestingCenter rc;rc.world=centerWorld;rc.level=level;rc.keptIDs={"plus0"};
        const auto parentWorld=Matrix4::translation(3,4,5)**quaternionMatrix(SourceCamera::eulerQuaternion({-5,9,11}));
        rc.keptParents.emplace("plus0",parentWorld);
        check(!rc.swing({0,0,0,1}).has_value(),"Identity turn produces no LevelSwing");
        const auto midSwing=rc.swing(mid);check(midSwing.has_value(),"Mid-swing produces a LevelSwing");
        close(midSwing->share,.75,1e-9,"Mid-swing share matches OutQuad(.5)");
        const auto fullSwing=rc.swing(level);check(fullSwing.has_value()&&fullSwing->share==1.&&fullSwing->keptTurns.size()==1,"Full swing has share 1 and kept turn");
        const auto keptM=*quaternionMatrix(fullSwing->keptTurns[0].second);
        const auto plusWorld=levelMat*parentWorld*keptM;
        // Rotational basis of levelMat * parentWorld * keptM must equal parentWorld's resting basis!
        for(unsigned c=0;c<3;++c)for(unsigned r=0;r<3;++r)close(plusWorld.values[c*4+r],parentWorld.values[c*4+r],1e-10,"Kept turn undoes levelMat in the parent's space");
    }
}
}
int main(int argc,char**argv){try{check(argc==2,"Pass independent camera fixture");std::ifstream stream(argv[1],std::ios::binary);check(bool(stream),"Camera fixture opens");std::string bytes((std::istreambuf_iterator<char>(stream)),{});run(Json::parse(bytes));std::cout<<"Passed "<<checks<<" camera/gyro contracts\n";return 0;}catch(const std::exception&e){std::cerr<<e.what()<<'\n';return 1;}}
