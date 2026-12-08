// LanvizeBeautyKit
// 两个 App（WebRTCDemo / LanjingBeautyFliter）共享的美颜模块。
//
// 命门约定：gpupixel 在整个依赖图中只被本包声明一次（见 Package.swift），
// 从而保证 `FilterEngine.engine` 为唯一全局单例。
//
// ## 为什么 gpupixel 不再 `@_exported`
//
// 上面那条约定保的是「只有一个引擎实例」，但 `@_exported import gpupixel` 把
// `FilterEngine.engine` 连同它全部可变入口一起交给了宿主。于是「唯一实例」成立，
// 而「只有 Kit 能改它」不成立——宿主可以在 Kit 不知情时清掉滤镜链、替掉参数、
// 换掉 filterHandle 的绑定，Kit 的缓存状态随之与引擎脱节，
// 症状是美颜设置看着还在、画面上却没了。
//
// 宿主实际用到的 gpupixel 符号只有一处（`FilterEngine.engine.filter.clear()`），
// 已由 `LanvizeBeauty.releaseResources()` 替代。用一个具名函数换掉整个模块的
// 可见性，代价是宿主少了一条它本不该有的旁路。
//
// SVProgressHUD 仍然 re-export：它同样污染命名空间，但那只是命名空间，
// 背后没有任何 Kit 需要维护的不变量——两者严重程度不同，别混作一件事处理。

@_exported import SVProgressHUD
