/* 链接探针：验证所选核心静态库能独立满足全部 ypq_ 符号。
 *
 * 它也是 build.sh 的「只链接一个核心 .a」断言对象：任何 duplicate symbol
 * 或缺失符号都会在这里暴露，而不是等到 Xcode 出包时才炸。
 */
#include <stdint.h>
#include <stdio.h>

typedef struct ypq_ring_buffer ypq_ring_buffer;
typedef struct ypq_route_binding ypq_route_binding;
typedef struct ypq_device_render_session ypq_device_render_session;
typedef struct ypq_device_render_host ypq_device_render_host;

extern ypq_ring_buffer *ypq_ring_buffer_create(uint32_t capacity_frames);
extern uint32_t ypq_ring_buffer_available_to_write(const ypq_ring_buffer *buffer);
extern uint32_t ypq_ring_buffer_write(
    ypq_ring_buffer *buffer,
    const float *interleaved_stereo_frames,
    uint32_t frame_count
);
extern void ypq_ring_buffer_destroy(ypq_ring_buffer *buffer);

extern ypq_route_binding *ypq_route_binding_create(uint32_t capacity_frames);
extern void ypq_route_binding_destroy(ypq_route_binding *binding);

extern ypq_device_render_session *ypq_device_render_session_create_with_watermarks(
    ypq_route_binding *const *bindings,
    uint32_t binding_count,
    uint32_t binding_capacity_frames,
    uint32_t max_callback_frames,
    double target_nominal_rate,
    uint32_t target_fill_frames,
    uint32_t pre_roll_frames,
    uint32_t low_frames,
    uint32_t high_frames
);
extern void ypq_device_render_session_render(
    ypq_device_render_session *session,
    float *interleaved_stereo_output,
    uint32_t frame_count
);
extern void ypq_device_render_session_destroy(ypq_device_render_session *session);

extern ypq_device_render_host *ypq_device_render_host_create(
    ypq_device_render_session *initial
);
extern void ypq_device_render_host_render(
    ypq_device_render_host *host,
    float *interleaved_stereo_output,
    uint32_t frame_count
);
extern void ypq_device_render_host_destroy(ypq_device_render_host *host);

int main(void) {
    float frames[64 * 2] = {0};
    ypq_ring_buffer *ring = ypq_ring_buffer_create(16);
    if (ring == NULL) return 1;
    printf("ring avail=%u\n", (unsigned)ypq_ring_buffer_available_to_write(ring));
    printf("ring write=%u\n", (unsigned)ypq_ring_buffer_write(ring, frames, 8));
    ypq_ring_buffer_destroy(ring);

    ypq_route_binding *binding = ypq_route_binding_create(512);
    if (binding == NULL) return 1;
    ypq_device_render_session *session = ypq_device_render_session_create_with_watermarks(
        &binding, 1, 512, 64, 48000.0, 32, 16, 16, 512
    );
    if (session == NULL) return 1;
    ypq_device_render_host *host = ypq_device_render_host_create(session);
    if (host == NULL) return 1;
    ypq_device_render_host_render(host, frames, 64);
    ypq_device_render_host_destroy(host);
    ypq_route_binding_destroy(binding);
    printf("link-probe ok\n");
    return 0;
}
