// CKFeatureStitch.h — 飞书同款长截图拼接内核的 C 接口（OpenCV ORB 特征点配对）。
//
// 纯 C 接口，不向 Swift 暴露任何 C++ / Objective-C 类型。
// 约定：所有灰度图都是 8 位单通道、行主序；`bytesPerRow` 可以大于 `width`。
// 位移 `scrollDownRows` 以「全分辨率行」计，> 0 表示内容在画面里向上移动了这么多行
// （即页面向下滚动了），< 0 表示页面向上滚动。

#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct CKGrayView {
    const uint8_t *pixels;
    int32_t width;
    int32_t height;
    int32_t bytesPerRow;
} CKGrayView;

/// 一帧画面：两种尺度的灰度图 + 预先算好的特征点。不透明结构体，由下面的函数创建和释放。
///
/// `work` 是等比缩小后的灰度图（约 720 宽），用来找特征点；
/// `exact` 是「行数不变、列抽样」的灰度图，用来把位移精确到全分辨率的一行。
/// 每帧的特征点只在创建时算一次：先当「当前帧」参与比对，被接受后直接当「参考帧」。
typedef struct CKFeatureFrame CKFeatureFrame;

enum {
    /// 找到了可信的位移（`scrollDownRows` 非 0）。
    CKFeatureStatusMoved = 0,
    /// 两帧内容相同（没有滚动）。
    CKFeatureStatusUnchanged = 1,
    /// 证据不足：特征点太少、配对太少，或重叠区对不上。
    CKFeatureStatusInsufficient = 2,
    /// 画面在缩放而不是平移（上下两半的位移对不上）。
    CKFeatureStatusScaleChanged = 3,
    /// 内核内部出错（输入非法等）。
    CKFeatureStatusFailed = 4,
};

typedef struct CKFeatureMatchOptions {
    /// ORB 特征点数量上限。
    int32_t features;
    /// 配对距离比上限（Lowe ratio，越小越严）。
    double ratioThreshold;
    /// 允许的最大水平错位（工作尺度像素）：纯竖直滚动之外的配对不参与分组。
    double horizontalTolerance;
    /// 最大位移组至少要有的配对数。
    int32_t minimumSupport;
    /// 最大位移组至少占「这个位移下参考帧里可能配得上的特征点」的比例
    /// （重叠区以外的特征点本来就不可能配上，不算进分母）。
    double minimumSupportRatio;
    /// 重叠区截尾均分的上限（0–255 灰度差），超过视为对不上。
    double maximumResidual;
    /// 逐像素复核的候选位移个数上限。
    int32_t candidateLimit;
    /// 参与复核的候选至少要达到最大组配对数的这个比例。
    double candidateRatio;
    /// 期望位移（全分辨率行，自动滚动知道步长；0 表示没有先验）。几个候选的
    /// 重叠区分数打平时，取离它最近的那个——周期版式里真位移和「差一个周期」
    /// 的假位移可能同样可信，飞书在这里会直接选配对数最多的而拼错。
    int32_t expectedRows;
} CKFeatureMatchOptions;

enum { CKFeatureCandidateLimit = 8 };

typedef struct CKDisplacementCandidate {
    /// 候选位移（工作尺度，整行）。
    double rows;
    /// 支持它的配对数（含相邻 1 行）。
    int32_t matches;
    /// 按这个位移对齐后重叠区的截尾均分，越小越可信；-1 = 没有参与复核。
    double residual;
    /// 这个位移下参与打分的有内容小块数；-1 = 没有参与复核。
    int32_t informativeTiles;
} CKDisplacementCandidate;

typedef struct CKFeatureMatchResult {
    int32_t status;
    int32_t scrollDownRows;
    /// 入选位移组的配对数。
    int32_t matches;
    /// 参考帧里找到的特征点数。
    int32_t keypoints;
    /// 当前帧里找到的特征点数。
    int32_t currentKeypoints;
    /// 入选位移在全分辨率上的重叠区截尾均分。
    double residual;
    /// 参与打分的有内容小块数（纯色块不算）。
    int32_t informativeTiles;
    /// 本次比对的耗时（毫秒，不含两帧各自找特征点的时间）。
    double costMs;
    CKDisplacementCandidate candidates[CKFeatureCandidateLimit];
    int32_t candidateCount;
} CKFeatureMatchResult;

/// 把选项填成默认值。
void CKFeatureMatchOptionsSetDefaults(CKFeatureMatchOptions *options);

/// 建立一帧：拷贝两种尺度的灰度图并在工作尺度上找特征点。输入非法时返回 NULL。
/// `options` 可以为 NULL（用默认值）；两帧的特征点数量上限必须一致。
CKFeatureFrame *CKFeatureFrameCreate(
    const CKGrayView *work,
    const CKGrayView *exact,
    const CKFeatureMatchOptions *options
);
void CKFeatureFrameRelease(CKFeatureFrame *frame);
/// 这一帧找到的特征点数（诊断用）。
int32_t CKFeatureFrameKeypointCount(const CKFeatureFrame *frame);

/// 快速判断当前帧是否和参考帧「没有变化」：只比像素、不算特征点。
/// 动图、闪烁的光标只会弄脏少数几块，仍算没有变化。尺寸不一致时返回 false。
bool CKFeatureReferenceMatchesExactly(const CKFeatureFrame *reference, const CKGrayView *currentExact);

/// 当前帧与参考帧比对。两帧的两种尺度尺寸必须各自一致。
void CKFeatureMatch(
    const CKFeatureFrame *reference,
    const CKFeatureFrame *current,
    const CKFeatureMatchOptions *options,
    CKFeatureMatchResult *result
);

/// OpenCV 版本号，形如 "4.14.0"。
const char *CKFeatureOpenCVVersion(void);

#ifdef __cplusplus
}
#endif
