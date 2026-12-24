#include <metal_stdlib>
using namespace metal;

kernel void aircap_passthrough_half(
    texture2d<half, access::read> inTex [[texture(0)]],
    texture2d<half, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }
    outTex.write(inTex.read(gid), gid);
}
