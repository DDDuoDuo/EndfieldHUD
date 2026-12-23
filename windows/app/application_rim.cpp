#include "app/application_impl.hpp"
#include "app/application_audio.hpp"
#include "modules/hud_design_format.hpp"
#include "native/hud_design_automation.hpp"

namespace endfield::app {
namespace {
using source::RimKind;
constexpr std::string_view rimID(RimKind kind) {
    return kind == RimKind::volume ? "rim.volume" : "rim.brightness";
}

// The host draws both sliders in the source plane. As with the desktop clock,
// the automation group is materialized only when a client asks for the tree.
class RimAutomation final : public ModuleOwner {
    gpu::AutomationTreeHost callbacks_;
    std::unique_ptr<gpu::AutomationTree> tree_;
public:
    explicit RimAutomation(gpu::AutomationTreeHost callbacks) : callbacks_(std::move(callbacks)) {}
    std::string_view name() const noexcept override { return "rim"; }
    bool automationRefresh(IRawElementProviderFragmentRoot* root) override {
        if (!tree_ || tree_->root() != root) {
            callbacks_.root = root;
            tree_ = std::make_unique<gpu::AutomationTree>(callbacks_);
        }
        return tree_->refresh();
    }
    std::size_t automationCount() const override { return tree_ ? tree_->size() : 0; }
    long automationChild(std::size_t i, IRawElementProviderFragment** out) const override {
        return tree_ ? tree_->child(i, out) : ModuleOwner::automationChild(i, out);
    }
    long automationFromPoint(double x, double y, IRawElementProviderFragment** out) const override {
        return tree_ ? tree_->fromPoint(x, y, out) : ModuleOwner::automationFromPoint(x, y, out);
    }
    void automationDisconnect() noexcept override { tree_.reset(); }
};
}

void Application::Impl::constructRimControls() {
    if (production() && !args.isolatedDataRoot) {
        rimDevices = std::make_unique<gpu::RimDevices>(audio.get(),
            audioNotice(static_cast<HWND>(host.hwnd()), audioMessage, serviceGeneration));
    } else if (args.moduleCoverage) {
        rimDevices = std::make_unique<gpu::RimDevices>();
        rimDisplay.emplace();
        rimDisplay->internal = true;
        rimDisplay->persistentID = u"fixture.internal";
    } else return;
    rimCues = std::make_unique<RimCues>(rasterizer);
    gpu::AutomationTreeHost view;
    view.nodes = [this] {
        std::vector<gpu::AutomationNode> nodes;
        if (!rimAcceptsInput()) return nodes;
        constexpr auto range = core::SliderRange::percent();
        const auto language = watchAppearance.language;
        for (auto kind : source::rimKinds) {
            const auto value = rimControl(kind).reading();
            if (!value || !session->rimBounds(kind)) continue;
            auto& node = nodes.emplace_back();
            node.id = rimID(kind);
            node.name = kind == RimKind::volume ? core::localized("Output volume","输出音量",language)
                                                : core::localized("Brightness","亮度",language);
            node.role = gpu::AutomationNode::Role::slider;
            node.space = static_cast<std::uint8_t>(kind);
            node.minimum = range.minimum;
            node.maximum = range.maximum;
            node.step = range.step;
            node.number = value->percent;
            node.value = value->dimmed ? core::localized("MUTED","已静音",language)
                : modules::design::formatValue(modules::design::ValueFormat::percent, value->percent);
        }
        return nodes;
    };
    view.toScreen = [this](core::Rect, std::uint8_t space) {
        return gpu::screenReaderClientToScreen(host.hwnd(), metrics.scale, session->rimBounds(static_cast<RimKind>(space)));
    };
    view.setValue = [this](std::string_view id, double value) {
        if (!rimAcceptsInput() || rimHeld || !std::isfinite(value)) return false;
        for (auto kind : source::rimKinds) {
            if (id != rimID(kind) || !rimControl(kind).reading()) continue;
            rimControl(kind).adjust(value);
            syncRim(now());
            return true;
        }
        return false;
    };
    view.changed = [this] { refresh(now()); };
    rimAutomation = std::make_unique<RimAutomation>(std::move(view));
    registry.add(*rimAutomation);
}

gpu::RimDeviceControl& Application::Impl::rimControl(RimKind kind) {
    return kind == RimKind::volume ? rimDevices->volume() : rimDevices->brightness();
}

void Application::Impl::presentRim(bool visible, double time, bool reread) {
    if (!rimDevices) return;
    rimDevices->setVolumePresented(visible && configuration.volumeOnRim());
    rimDevices->setBrightnessDisplay(visible && configuration.brightnessOnRim() && rimDisplay ? &*rimDisplay : nullptr, reread);
    if (!visible) {
        rimHovered.reset();
        session->setRimEmphasis({}, {}, time);
    }
    syncRim(time);
}

void Application::Impl::syncRim(double time) {
    if (!closing) session->setRimReadings({rimDevices->volume().reading(), rimDevices->brightness().reading()}, time);
    if (rimHeld && !rimControl(*rimHeld).isDragging()) session->setRimEmphasis({}, {}, time);
    automationChanged();
}

bool Application::Impl::rimAcceptsInput() {
    return rimDevices && allowsInputBesidePlacement() && !notes->menuOpen() &&
        !registry.any([](ModuleOwner& o) { return o.capturesPointer(); }, "rim");
}

std::optional<RimKind> Application::Impl::rimAt(core::Point p) {
    if (!rimDevices) return {};
    const auto kind = session->rimMeter(p);
    if (!kind || !rimAcceptsInput() || !rimControl(*kind).reading() || topElementAt(p) || clockPoint(p)) return {};
    if (registry.first(ModuleRegistry::Chain::pointer, [&](ModuleOwner& o, const ModuleRouting&) {
        return o.controlCovers(p);
    }, "rim")) return {};
    return kind;
}

void Application::Impl::finishRimGesture(bool cancelled, double time) {
    if (!rimHeld) return;
    auto& control = rimControl(*rimHeld);
    if (cancelled) control.cancel(); else control.end();
    rimHeld.reset();
    rimHovered.reset();
    environment.pointerLocked = pointerLocked();
    session->setEnvironment(environment, time);
    session->setRimEmphasis({}, {}, time);
    syncRim(time);
    // ReleaseCapture can send a synchronous captureLost.
    host.capturePointer(false);
}

bool Application::Impl::rimPointer(const PointerEvent& e, core::Point p, double time) {
    if (!rimDevices) return false;
    if (rimHeld) {
        auto& control = rimControl(*rimHeld);
        if (e.kind == PointerKind::captureLost || (e.kind == PointerKind::up && e.button == PointerButton::left)) {
            finishRimGesture(e.kind == PointerKind::captureLost, time);
            refresh(hostTime(time));
        } else if (e.kind == PointerKind::move && control.isDragging()) {
            if (!rimAcceptsInput()) {
                // Stop writing behind a newly opened menu or transition.
                // The rim still consumes the matching release.
                control.cancel();
                syncRim(time);
                markPointerDirty(true);
            } else if (const auto fraction = session->rimFraction(*rimHeld, p)) {
                control.drag(*fraction);
                syncRim(time);
                markPointerDirty(true);
            }
        }
        return true;
    }
    if (e.kind == PointerKind::move || e.kind == PointerKind::leave) {
        const auto hovered = e.kind == PointerKind::move ? rimAt(p) : std::nullopt;
        if (hovered != rimHovered) {
            rimHovered = hovered;
            session->setRimEmphasis(hovered, {}, time);
            markPointerDirty(false);
        }
        return false;
    }
    if ((e.kind != PointerKind::down && e.kind != PointerKind::doubleClick) || e.button != PointerButton::left) return false;
    const auto kind = rimAt(p);
    if (!kind) return false;
    const auto fraction = session->rimFraction(*kind, p);
    if (!fraction) return false;
    if (designOverlay) designOverlay->context().editorFocusMoved();
    if (!rimAcceptsInput() || !rimControl(*kind).begin(*fraction)) return false;
    rimHeld = kind;
    environment.pointer = p;
    environment.pointerLocked = true;
    session->setEnvironment(environment, time);
    session->setRimEmphasis({}, kind, time);
    syncRim(time);
    host.capturePointer(true);
    refresh(hostTime(time));
    return true;
}
} // namespace endfield::app
