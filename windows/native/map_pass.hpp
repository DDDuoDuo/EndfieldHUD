#pragma once
#include <memory>

struct ID3D11Device;
struct ID3D11DeviceContext;
struct ID3D11RenderTargetView;
struct ID3D11DepthStencilView;

namespace endfield::native {
// The renderer owns the device, the view and the per-surface resources. A
// retained command holds only scene inputs, so it can replay on a new device.
struct MapTarget {
    ID3D11Device* device;
    ID3D11DeviceContext* context;
    ID3D11RenderTargetView* color;
    ID3D11DepthStencilView* depth;
    unsigned side;
    std::shared_ptr<void>& cache;
};
struct MapPass {
    virtual ~MapPass() = default;
    virtual bool multisample() const noexcept { return false; }
    virtual void draw(MapTarget&) const = 0;
};
}
