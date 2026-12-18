// CKFeatureStitch.mm — 飞书同款长截图拼接内核（OpenCV ORB 特征点配对）。
//
// 飞书的做法（从它自己的日志 ORBMatch.cpp 里读出来的）：每一帧都和「上一张被接受
// 的画面」找特征点、配对，把位移相同的配对归成一组，**人最多的那组说了算**，组里
// 人数不够就拒收。这套做法在版式周期性重复的页面上会锁到错的周期（实测 300 行
// 一拍滚完整页，59 次里错 3 次，每次丢一整节），所以这里多两道飞书没有的闸：
//   1. 前几名候选都拿重叠区逐像素打分，分数最接近 0 的才赢，打平再看先验；
//   2. 粗定位只在缩小后的图上做，最终位移再回到原始分辨率逐行精修到正好一行。

#import "CKFeatureStitch.h"

#include <opencv2/core.hpp>
#include <opencv2/core/version.hpp>
#include <opencv2/features2d.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <new>
#include <vector>

namespace {

using cv::Mat;

double nowMilliseconds() {
    using namespace std::chrono;
    return double(duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count()) / 1e6;
}

/// 借用调用方的缓冲区，不拷贝。
Mat wrap(const CKGrayView &view) {
    return Mat(view.height, view.width, CV_8UC1,
               const_cast<uint8_t *>(view.pixels), view.bytesPerRow);
}

bool validView(const CKGrayView *view, int32_t minimumWidth) {
    return view && view->pixels && view->width >= minimumWidth && view->height >= 8
        && view->bytesPerRow >= view->width;
}

/// 重叠区的「截尾均分」：把重叠区切成小块（横向 8 块 × 纵向 16 行一块），逐块求
/// 平均灰度差，丢掉最差的 28% 块再平均。
///
/// 按块而不是按整行：轮播横幅、视频、闪烁的标记这些不跟着内容走的区域只占画面的一角，
/// 按整行求平均会污染它们经过的每一行——占了半个画面宽度的轮播能让正确位移的得分
/// 高到被拒（动画页实测 25–29 分，门槛是 18）。按块算，它们只弄脏自己那几块，
/// 截尾时被丢掉，正确位移的得分回到 0 附近。
///
/// 只统计有内容的块——两边都是纯色的块在任何一个位移上得分都是 0，没有判别力，
/// 大片留白会让错的位移看起来和对的一样好。
struct RobustScore {
    double score = 1e9;
    int informativeTiles = 0;
    /// 比对区域里一共有多少块（含两边都是纯色、没参与打分的块）。
    int tiles = 0;

    /// 证据够不够下结论，要和对手比着看（见 CKFeatureMatch ④）：分数超上限的候选
    /// 不可信；可信候选里，有内容的块太少（页面底部的大片留白）的证据不足——
    /// 实测动画页滚到底时，「向上 485 行」的假位移就靠底部留白得了 0.03 分。
};

/// 画面没有变化时的截尾均分上限。动图、闪烁的光标只会弄脏少数几块，截尾后仍算「没变」。
const double unchangedScore = 0.5;

RobustScore robustScore(const Mat &reference, const Mat &current, int scrollDown) {
    const int height = reference.rows;
    const int width = reference.cols;
    const int overlap = height - std::abs(scrollDown);
    if (overlap < 16 || width < 16) return {};
    const int edge = std::max(1, overlap / 10);
    const int referenceOffset = scrollDown > 0 ? scrollDown : 0;
    const int currentOffset = scrollDown > 0 ? 0 : -scrollDown;
    const int xStart = width / 10;
    const int xEnd = width - width / 10;
    if (xEnd - xStart < 8) return {};

    const int tileColumns = 8;
    const int tileRows = 16;
    std::vector<double> tileScores;
    for (int y = edge; y < overlap - edge; y += tileRows) {
        const int rows = std::min(tileRows, overlap - edge - y);
        for (int column = 0; column < tileColumns; ++column) {
            const int x0 = xStart + (xEnd - xStart) * column / tileColumns;
            const int x1 = xStart + (xEnd - xStart) * (column + 1) / tileColumns;
            int referenceMin = 255, referenceMax = 0, currentMin = 255, currentMax = 0;
            long total = 0;
            for (int row = 0; row < rows; ++row) {
                const uint8_t *referenceRow = reference.ptr<uint8_t>(referenceOffset + y + row);
                const uint8_t *currentRow = current.ptr<uint8_t>(currentOffset + y + row);
                for (int x = x0; x < x1; ++x) {
                    const int referenceValue = referenceRow[x];
                    const int currentValue = currentRow[x];
                    total += std::abs(referenceValue - currentValue);
                    referenceMin = std::min(referenceMin, referenceValue);
                    referenceMax = std::max(referenceMax, referenceValue);
                    currentMin = std::min(currentMin, currentValue);
                    currentMax = std::max(currentMax, currentValue);
                }
            }
            if (referenceMax - referenceMin < 24 && currentMax - currentMin < 24) continue;
            tileScores.push_back(double(total) / double(rows * (x1 - x0)));
        }
    }
    RobustScore result;
    result.informativeTiles = static_cast<int>(tileScores.size());
    if (tileScores.size() < 8) return result;
    std::sort(tileScores.begin(), tileScores.end());
    const size_t kept = std::max<size_t>(1, tileScores.size() * 72 / 100);
    double sum = 0;
    for (size_t index = 0; index < kept; ++index) sum += tileScores[index];
    result.score = sum / double(kept);
    return result;
}

struct Pair {
    float referenceY;
    float dy;  // > 0：内容向上移动（页面向下滚）
};

struct Group {
    int rows;
    int matches;
    double residual = 1e9;
};

void finish(CKFeatureMatchResult &result, int status, double started) {
    result.status = status;
    result.costMs = nowMilliseconds() - started;
}

}  // namespace

struct CKFeatureFrame {
    Mat work;
    Mat exact;
    std::vector<cv::KeyPoint> keypoints;
    Mat descriptors;
    /// 全分辨率行数 ÷ 工作尺度行数。
    double rowScale = 1;
    int features = 0;
};

void CKFeatureMatchOptionsSetDefaults(CKFeatureMatchOptions *options) {
    if (!options) return;
    options->features = 1000;
    options->ratioThreshold = 0.8;
    options->horizontalTolerance = 2;
    options->minimumSupport = 16;
    options->minimumSupportRatio = 0.10;
    options->maximumResidual = 18;
    options->candidateLimit = 6;
    options->candidateRatio = 0.3;
    options->expectedRows = 0;
}

CKFeatureFrame *CKFeatureFrameCreate(
    const CKGrayView *work,
    const CKGrayView *exact,
    const CKFeatureMatchOptions *options
) {
    if (!validView(work, 32) || !validView(exact, 8)) return nullptr;
    // 画面只有几百像素宽，多线程只会添乱；也免得每次比对的耗时抖动。
    cv::setNumThreads(1);
    CKFeatureMatchOptions defaults;
    CKFeatureMatchOptionsSetDefaults(&defaults);
    const CKFeatureMatchOptions &settings = options ? *options : defaults;

    CKFeatureFrame *frame = new (std::nothrow) CKFeatureFrame();
    if (!frame) return nullptr;
    try {
        frame->work = wrap(*work).clone();
        frame->exact = wrap(*exact).clone();
        frame->features = std::min(4000, std::max(200, settings.features));
        cv::Ptr<cv::ORB> orb = cv::ORB::create(
            frame->features, 1.2f, 8, 19, 0, 2, cv::ORB::HARRIS_SCORE, 31, 20);
        orb->detectAndCompute(frame->work, cv::noArray(), frame->keypoints, frame->descriptors);
    } catch (const std::exception &) {
        delete frame;
        return nullptr;
    }
    frame->rowScale = double(exact->height) / double(work->height);
    return frame;
}

void CKFeatureFrameRelease(CKFeatureFrame *frame) {
    delete frame;
}

int32_t CKFeatureFrameKeypointCount(const CKFeatureFrame *frame) {
    return frame ? static_cast<int32_t>(frame->keypoints.size()) : 0;
}

bool CKFeatureReferenceMatchesExactly(const CKFeatureFrame *reference, const CKGrayView *currentExact) {
    if (!reference || !validView(currentExact, 8)) return false;
    const Mat exact = wrap(*currentExact);
    if (exact.rows != reference->exact.rows || exact.cols != reference->exact.cols) return false;
    return robustScore(reference->exact, exact, 0).score < unchangedScore;
}

void CKFeatureMatch(
    const CKFeatureFrame *reference,
    const CKFeatureFrame *current,
    const CKFeatureMatchOptions *options,
    CKFeatureMatchResult *result
) {
    if (!result) return;
    *result = CKFeatureMatchResult{};
    const double started = nowMilliseconds();
    if (!reference || !current || !options) {
        finish(*result, CKFeatureStatusFailed, started);
        return;
    }
    if (reference->work.rows != current->work.rows || reference->work.cols != current->work.cols
        || reference->exact.rows != current->exact.rows || reference->exact.cols != current->exact.cols
        || reference->features != current->features) {
        finish(*result, CKFeatureStatusFailed, started);
        return;
    }
    result->keypoints = static_cast<int>(reference->keypoints.size());
    result->currentKeypoints = static_cast<int>(current->keypoints.size());
    if (reference->descriptors.empty() || current->descriptors.empty()
        || reference->keypoints.size() < 8 || current->keypoints.size() < 8) {
        finish(*result, CKFeatureStatusInsufficient, started);
        return;
    }

    try {
        const Mat &work = current->work;
        const Mat &exact = current->exact;

        // ① 一模一样的画面直接丢掉（飞书日志里的 not move），不用再配对。
        if (robustScore(reference->exact, exact, 0).score < unchangedScore) {
            finish(*result, CKFeatureStatusUnchanged, started);
            return;
        }

        // ② 两帧的特征点配对（k 近邻 + 距离比筛掉歧义配对），只留纯竖直的。
        std::vector<std::vector<cv::DMatch>> nearest;
        cv::BFMatcher matcher(cv::NORM_HAMMING);
        matcher.knnMatch(reference->descriptors, current->descriptors, nearest, 2);
        const double horizontalTolerance = std::max(1.0, options->horizontalTolerance);
        const double ratioThreshold = options->ratioThreshold > 0 ? options->ratioThreshold : 0.8;
        std::vector<Pair> pairs;
        for (const std::vector<cv::DMatch> &candidates : nearest) {
            if (candidates.size() < 2) continue;
            if (candidates[0].distance >= ratioThreshold * candidates[1].distance) continue;
            const cv::KeyPoint &referencePoint = reference->keypoints[candidates[0].queryIdx];
            const cv::KeyPoint &currentPoint = current->keypoints[candidates[0].trainIdx];
            const float dx = referencePoint.pt.x - currentPoint.pt.x;
            const float dy = referencePoint.pt.y - currentPoint.pt.y;
            if (std::abs(dx) > horizontalTolerance) continue;
            pairs.push_back({referencePoint.pt.y, dy});
        }
        if (pairs.size() < 8) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }

        // ③ 按位移分组：相邻 1 行并进同一组，配对数最多的几组成为候选。
        int largest = 0;
        for (const Pair &pair : pairs) largest = std::max(largest, int(std::abs(pair.dy)) + 2);
        std::vector<int> histogram(static_cast<size_t>(largest) * 2 + 1, 0);
        auto binOf = [largest](float rows) {
            return std::min(2 * largest, std::max(0, int(std::lround(rows)) + largest));
        };
        for (const Pair &pair : pairs) ++histogram[static_cast<size_t>(binOf(pair.dy))];
        std::vector<int> smoothed(histogram.size());
        for (size_t index = 0; index < histogram.size(); ++index) {
            int sum = histogram[index];
            if (index > 0) sum += histogram[index - 1];
            if (index + 1 < histogram.size()) sum += histogram[index + 1];
            smoothed[index] = sum;
        }
        std::vector<int> order(histogram.size());
        for (size_t index = 0; index < order.size(); ++index) order[index] = int(index);
        std::stable_sort(order.begin(), order.end(), [&smoothed](int lhs, int rhs) {
            return smoothed[static_cast<size_t>(lhs)] > smoothed[static_cast<size_t>(rhs)];
        });
        std::vector<Group> groups;
        const int wantedGroups = std::min(int(CKFeatureCandidateLimit), std::max(1, options->candidateLimit));
        for (int index : order) {
            if (smoothed[static_cast<size_t>(index)] == 0) break;
            if (static_cast<int>(groups.size()) >= wantedGroups) break;
            // 非极大值抑制：已经收了相邻 2 行以内的组，这一组是同一个峰的肩膀。
            bool duplicate = false;
            for (const Group &group : groups) {
                if (std::abs(group.rows - (index - largest)) <= 2) { duplicate = true; break; }
            }
            if (duplicate) continue;
            groups.push_back({index - largest, smoothed[static_cast<size_t>(index)], 1e9});
        }
        if (groups.empty()) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }
        for (size_t index = 0; index < groups.size(); ++index) {
            result->candidates[index].rows = groups[index].rows;
            result->candidates[index].matches = groups[index].matches;
            result->candidates[index].residual = -1;
            result->candidates[index].informativeTiles = -1;
        }
        result->candidateCount = static_cast<int>(groups.size());

        // 置信度闸门（飞书同款思路，分母不同）：最大组的人数至少要占「这个位移下可能
        // 配得上的特征点」的 10%。飞书按整帧特征点总数算，位移一大、重叠区一窄，
        // 能配上的对子本来就少，再拿总数当分母就会把正常的大步滚动全部拒收
        // （它自己 800 行一步在普通选区上永远拼不上，就是这个原因）。
        const int edgeRows = 19;  // ORB 不在离画面边缘 19 像素以内取点
        auto availableFor = [&reference, edgeRows](int rows) {
            const int first = edgeRows + std::max(0, rows);
            const int last = reference->work.rows - edgeRows + std::min(0, rows);
            int count = 0;
            for (const cv::KeyPoint &point : reference->keypoints) {
                if (point.pt.y >= first && point.pt.y < last) ++count;
            }
            return count;
        };
        const int available = availableFor(groups.front().rows);
        const int minimumSupport = std::max(
            options->minimumSupport, int(options->minimumSupportRatio * available));
        if (groups.front().matches < minimumSupport) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }

        // ④ 逐像素复核（飞书没有这一步）：够格的候选都按各自的位移对齐，
        //    给重叠区打分。版式周期性重复时，真位移和「差一个周期」的假位移
        //    都能凑到不少配对，只有对齐后画面真的重合的那个分数才接近 0。
        const int eligible = std::max(8, int(options->candidateRatio * groups.front().matches));
        const double expectedRows = options->expectedRows / reference->rowScale;
        const bool hasPrior = options->expectedRows != 0;
        const double maximumResidual = options->maximumResidual;
        // 先给够格的候选逐个打分（可信与否、证据多少，都要和对手比过才知道）。
        std::vector<char> scoredCandidates(groups.size(), 0);
        int mostCredibleTiles = 0;
        for (size_t index = 0; index < groups.size(); ++index) {
            if (groups[index].matches < eligible) continue;
            const RobustScore score = robustScore(reference->work, work, groups[index].rows);
            groups[index].residual = score.score;
            result->candidates[index].residual = score.score;
            result->candidates[index].informativeTiles = score.informativeTiles;
            scoredCandidates[index] = 1;
            if (score.score <= maximumResidual) {
                mostCredibleTiles = std::max(mostCredibleTiles, score.informativeTiles);
            }
        }
        auto consider = [&](size_t index, int &incumbent) {
            if (incumbent < 0) { incumbent = int(index); return; }
            const Group &best = groups[static_cast<size_t>(incumbent)];
            const Group &rival = groups[index];
            if (rival.residual < best.residual - 0.75) {
                incumbent = int(index);
                return;
            }
            // 打平的宽度跟着分数走：画面里有动画时，正确位移的得分本身就有几分的抖动，
            // 固定 0.75 的窗口会让「差一个周期」的假位移靠一点噪声胜出。
            const double tieWindow = std::max(0.75, 0.35 * std::max(rival.residual, best.residual));
            if (std::abs(rival.residual - best.residual) <= tieWindow) {
                // 打平：有先验就离先验近的赢，没有（或离得一样近）就配对多的赢（飞书的做法）。
                const double bestDistance = std::abs(best.rows - expectedRows);
                const double rivalDistance = std::abs(rival.rows - expectedRows);
                if (hasPrior && std::abs(rivalDistance - bestDistance) > 0.5) {
                    if (rivalDistance < bestDistance) incumbent = int(index);
                } else if (rival.matches > best.matches) {
                    incumbent = int(index);
                }
            }
        };
        // 三档候选，从宽到严：全部 → 可信（对齐后画面真的重合）→ 证据充足。
        // 有证据充足的就只在它们之间比；分数再漂亮，对不上画面的候选不能凭
        // 「参与打分的块多」胜出——实测选区里带进页面固定栏时，「没动」的候选
        // 拿着 60 分（对不上）却块数最多，把 0 分的真位移挤掉，整页判成没滚动。
        int chosen = -1;
        int chosenCredible = -1;
        int chosenReliable = -1;
        for (size_t index = 0; index < groups.size(); ++index) {
            if (!scoredCandidates[index]) continue;
            consider(index, chosen);
            if (groups[index].residual > maximumResidual) continue;
            consider(index, chosenCredible);
            if (result->candidates[index].informativeTiles >= 16
                && result->candidates[index].informativeTiles * 2 >= mostCredibleTiles) {
                consider(index, chosenReliable);
            }
        }
        if (chosenReliable >= 0) chosen = chosenReliable;
        else if (chosenCredible >= 0) chosen = chosenCredible;
        if (chosen < 0) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }
        const Group &selection = groups[static_cast<size_t>(chosen)];
        result->matches = selection.matches;

        // ⑤ 只认平移：入选组里的配对，按参考帧上的位置分成上下两半，平均位移
        //    必须一致，对不上说明画面在缩放。
        std::vector<Pair> inliers;
        double rowSum = 0;
        for (const Pair &pair : pairs) {
            if (std::abs(pair.dy - selection.rows) > 1.5) continue;
            inliers.push_back(pair);
            rowSum += pair.dy;
        }
        if (inliers.empty()) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }
        if (inliers.size() >= 12) {
            std::sort(inliers.begin(), inliers.end(),
                      [](const Pair &lhs, const Pair &rhs) { return lhs.referenceY < rhs.referenceY; });
            const size_t half = inliers.size() / 2;
            auto meanDisplacement = [&inliers](size_t begin, size_t end) {
                double sum = 0;
                for (size_t index = begin; index < end; ++index) sum += inliers[index].dy;
                return sum / double(end - begin);
            };
            const double drift = std::abs(meanDisplacement(0, half) - meanDisplacement(half, inliers.size()));
            if (drift > 1.5) {
                finish(*result, CKFeatureStatusScaleChanged, started);
                return;
            }
        }

        // ⑥ 回到原始分辨率精修：粗定位是缩小图上的整行，换算回去会有 ±1~5 行的
        //    量化误差，直接拿去拼会错位。在它附近逐行试，取得分最低的那一行。
        const double estimate = rowSum / double(inliers.size()) * reference->rowScale;
        const int center = int(std::lround(estimate));
        const int reach = int(std::ceil(reference->rowScale)) + 1;
        int bestRows = 0;
        double bestScore = 1e9;
        bool scored = false;
        for (int rows = center - reach; rows <= center + reach; ++rows) {
            if (std::abs(rows) >= reference->exact.rows - 16) continue;
            const RobustScore score = robustScore(reference->exact, exact, rows);
            // 平分取离粗定位最近的：精修只负责修量化误差，不负责改判。
            if (!scored || score.score < bestScore - 1e-6
                || (std::abs(score.score - bestScore) <= 1e-6
                    && std::abs(rows - center) < std::abs(bestRows - center))) {
                bestRows = rows;
                bestScore = score.score;
                result->informativeTiles = score.informativeTiles;
                scored = true;
            }
        }
        result->residual = bestScore;
        if (!scored) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }
        if (bestRows == 0) {
            finish(*result, CKFeatureStatusUnchanged, started);
            return;
        }
        if (bestScore > options->maximumResidual) {
            finish(*result, CKFeatureStatusInsufficient, started);
            return;
        }
        result->scrollDownRows = bestRows;
        finish(*result, CKFeatureStatusMoved, started);
    } catch (const std::exception &) {
        finish(*result, CKFeatureStatusFailed, started);
    }
}

const char *CKFeatureOpenCVVersion(void) {
    return CV_VERSION;
}
