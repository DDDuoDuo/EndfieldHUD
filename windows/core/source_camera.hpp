#pragma once
#include "core/source_layout.hpp"
#include "core/scene.hpp"

namespace endfield::core::source {
// Pure port of HUDSourceWatchCamera and HUDSourceWatchGyroMotion. The host
// supplies its one animation clock; pointer movement creates no extra timer.
struct CameraLayout {
    Vec2 canvasSize{};
    double scale{}, screenAspect{}, worldHeight{}, verticalFieldOfViewDegrees{};
};
struct CameraFrame {
    Matrix4 view, projection, worldRoot;
    CameraLayout layout;
};
struct GPUCamera {
    Matrix4 projection, viewProjection, viewNoTranslationProjection, inverseView;
    Vec3 worldPosition{};
    std::array<float,4> uiProjectionParameters{};
};
struct GyroDefinition {
    bool enabled{};
    ScalarCurve pitchCurve, yawCurve;
    double maxPitch{},maxYaw{},duration{};
    static GyroDefinition fromJson(const Json&);
    // Unity input +Y up. A Windows client point needs a single height-y flip.
    Vec3 targetEuler(Vec2 mouseUnity,Vec2 screenSize,bool detect=true) const;
    Vec3 desktopTarget(Vec2 mouseTopLeft,Vec2 screenSize,double parallax=1,double perspective=1,bool detect=true) const;
};
class SourceCamera final {
public:
    // Display > Level HUD at one point of its eased swing between today's HUD
    // and the face-on HUD (Mac 229da501 / 39838c38, HUDSourceWatchCamera.LevelSwing).
    struct LevelSwing {
        // The HUD's turn about the centre node's origin, the desktop scene root's right-most factor.
        Matrix4 matrix;
        // How much of the full turn the HUD has made: 0 is today's HUD, 1 face-on.
        double share{};
        // Each kept node's extra turn about its own origin, in its parent's space:
        // parent^-1 x turn^-1 x parent, so the node faces the camera as it does today
        // while its origin moves with the HUD.
        std::vector<std::pair<std::string, Quaternion>> keptTurns;
    };
    // The centre node (MiddleDecoNode) at rest in the deployed pose, which one
    // full scene resolve gives the desktop (HUDSourceWatchCamera.RestingCenter).
    struct RestingCenter {
        Matrix4 world;
        std::optional<SourceRect> rect;
        std::optional<double> pixelsPerUnit;
        Quaternion level{0,0,0,1};
        std::vector<std::string> keptIDs;
        std::map<std::string, Matrix4, std::less<>> keptParents;
        Vec3 pivot() const noexcept { return {world.values[12], world.values[13], world.values[14]}; }
        // Level HUD at `turn`, a point of its eased swing from no turn to `level`;
        // nullopt with no turn, so an unlevelled HUD keeps today's frame and nodes exactly.
        std::optional<LevelSwing> swing(const Quaternion& turn) const;
    };
    explicit SourceCamera(const Json& runtimeRoot,double referenceResolutionScale=1.25);
    const GyroDefinition& gyro() const noexcept {return gyro_;}
    const Quaternion& rootRotation() const noexcept {return rootRotation_;}
    const std::string& worldRootID() const noexcept {return worldRootID_;}
    double runtimeFieldOfView(Vec2 screenSize) const;
    CameraLayout layout(Vec2 screenSize) const;
    CameraFrame frame(Vec2 screenSize,std::optional<Quaternion> localRotation={}) const;
    // The desktop frame: HUD position and UI scale move and scale the scene root
    // in canvas units, and Level HUD's turn comes last, in scene-root space, so
    // the shell, hit tests and every native plane share it.
    CameraFrame desktopFrame(Vec2 screenSize,const Quaternion& rotation,Vec2 hudOffset={},double hudScale=1,std::optional<Matrix4> level={}) const;
    // Level HUD's turn, read from the asset: the rotation in scene-root space
    // that brings the resting centre plane face-on to this camera, cancelling
    // WatchPanel_PC/Content's authored lean-back, yaw and roll.
    Quaternion levelRotation(const Matrix4& centerWorld) const;
    // Level HUD's turn as a matrix about the centre node's origin, so the HUD keeps its place and size.
    static Matrix4 levelMatrix(const Quaternion& rotation,Vec3 pivot);
    // The centre node in the deployed pose on a screen of this size: the native
    // plane's calibration, Level HUD's turn and pivot, and the resting parent
    // of each kept + mark (read only by swing()).
    std::optional<RestingCenter> restingCenter(const SceneDefinition&,const WatchAnimation&,std::string_view centerID,Vec2 screenSize,std::span<const std::string> keptIDs={}) const;
    GPUCamera gpu(const CameraFrame&) const;
    static Quaternion eulerQuaternion(Vec3 degrees);
private:
    std::string worldRootID_;
    GyroDefinition gyro_;
    Matrix4 cameraWorld_,worldParent_,view_;
    Vec3 rootPosition_{};
    Quaternion rootRotation_{};
    double fieldOfView_{},near_{},far_{},referenceScale_{};
};
class GyroMotion final {
public:
    explicit GyroMotion(Quaternion initial={0,0,0,1});
    Quaternion rotation(double time) const;
    bool retarget(Vec3 eulerDegrees,double time,double duration,bool reduceMotion=false);
    // Level HUD's turn: the same OutQuad slerp, toward a rotation rather than
    // Unity Euler angles, landing at once under Reduce Motion.
    bool retargetRotation(const Quaternion& target,double time,double duration,bool reduceMotion=false);
    void finishIfNeeded(double time);
    void stop(double time);
    bool isAnimating() const noexcept {return animating_;}
    Vec3 lastEuler() const noexcept {return lastEuler_;}
private:
    Quaternion start_,end_;
    Vec3 lastEuler_{};
    double startedAt_{},duration_{};
    bool animating_{};
};
Matrix4 inverseSourceMatrix(const Matrix4&);
} // namespace endfield::core::source
