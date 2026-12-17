/// 相邻帧位移的最终仲裁（纯逻辑）。
///
/// 两个证据源各有强弱：
/// - Vision 图像配准：亚像素精度，但在周期性/重复卡片内容上会把
///   “真实位移 + 整数个周期”当成最佳对齐，位移被系统性高估——
///   拼出来的长图会出现大面积重复段（实测一帧高估即可毁掉整张长图）。
/// - 灰度五分区投票：对周期锁相不敏感（各带独立找最优 + 共识门），
///   但量化到缩略图行，精度有限。
///
/// 因此仲裁规则是**投票为主、配准为辅**：
/// 1. 投票给出位移 → 配准同向且量级一致时用配准值精化；两路分歧时先信投票，
///    仅当配准通过了假设施加验证（灰度按其方向和量级直接对分）才允许它翻案：
///    同向取量级较小的一路（错的一方只会多报整数个周期），反向信配准的方向；
/// 2. 投票判“未变” → 配准声称移动时必须有近乎完美的灰度支持才放行；
/// 3. 投票无重叠 → 配准单独立场需通过假设施加验证（灰度按其方向和
///    量级直接对分），否则按不可信处理；
/// 4. 任何来源的位移超过单帧上限（默认 0.9 帧高）都视为不可信——
///    正常小步滚动到不了这个量级，能到的大多是锁错拍或页面跳变；
///    投票超上限时只剩配准，按规则 3 验证后才单独成立。
public enum ScrollDisplacementResolver {

    public struct Options: Sendable, Equatable {
        /// 投票与配准量级一致(±该比例×帧高)时,采用配准值精化
        public var agreementToleranceFraction: Double = 0.06
        /// 投票无重叠时,配准单独成立所需的灰度假设施加分门槛
        public var visionHypothesisMaximumScore: Double = 18
        /// 投票判“未变”时,配准声称移动所需的近乎完美分数
        public var visionHypothesisUnchangedMaximumScore: Double = 10
        /// 单帧最大可信位移(×帧高),超过返回 nil 让调用方按 mismatch 处理
        public var maximumJumpFraction: Double = 0.9

        public init() {}
    }

    /// - visionRows: Vision 配准的全分辨率有符号位移(nil=不可用)
    /// - grayMatch: 灰度五分区投票结果(nil=无重叠;offsetRows==0=未变)
    /// - visionHypothesisScore: 按 vision 方向和量级直接对分的灰度分
    ///   （visionRows 有效时由调用方用 scoreOffset 计算）
    /// - grayHeight / fullHeight: 灰度行 → 全分辨率行的换算
    /// - 返回: 全分辨率有符号位移(正=向下);nil=不可信(按 mismatch 处理)
    public static func resolve(
        visionRows: Int?,
        grayMatch: ScrollMatch?,
        visionHypothesisScore: Double?,
        grayHeight: Int,
        fullHeight: Int,
        options: Options = Options()
    ) -> Int? {
        guard grayHeight > 0, fullHeight > 0 else { return nil }
        let jumpCap = max(8, Int(Double(fullHeight) * options.maximumJumpFraction))
        let agreementTolerance = max(
            6,
            Int(Double(fullHeight) * options.agreementToleranceFraction)
        )

        let grayValue: Int? = grayMatch.flatMap { match -> Int? in
            guard match.offsetRows > 0 else { return 0 }
            let converted = max(1, Int((
                Double(match.offsetRows) / Double(grayHeight) * Double(fullHeight)
            ).rounded()))
            return match.direction == .down ? converted : -converted
        }

        let visionValue: Int? = visionRows
        let visionMoving = visionValue.map { abs($0) > 1 } ?? false

        // ① 投票有结论
        if let gray = grayValue {
            if gray == 0 {
                // 投票说画面未动:配准必须近乎完美才允许推翻
                if visionMoving, let vision = visionValue,
                   let score = visionHypothesisScore,
                   score <= options.visionHypothesisUnchangedMaximumScore,
                   abs(vision) <= jumpCap {
                    return vision
                }
                return 0
            }
            if let vision = visionValue, visionMoving, abs(vision) <= jumpCap,
               (vision > 0) == (gray > 0),
               abs(abs(vision) - abs(gray)) <= agreementTolerance {
                // 两票一致:用配准值精化(亚像素取整更准)
                return vision
            }
            // 不一致。投票自己超过单帧上限 = 投票不可信,退回“只剩配准”的
            // 规则 3:配准必须通过假设施加验证才单独成立,否则整体不可信。
            // (实测:配准 300 行、灰度分 0,投票 659 行超上限——一刀切判不可信
            // 会让这一帧走尾部重锚,重锚在周期页面上抓到 −167 行,整段回退。)
            guard abs(gray) <= jumpCap else {
                if let vision = visionValue, visionMoving, abs(vision) <= jumpCap,
                   let score = visionHypothesisScore,
                   score <= options.visionHypothesisMaximumScore {
                    return vision
                }
                return nil
            }
            // 配准若连自己的假设都没通过灰度验证(典型:锁到重复卡片的周期
            // 倍数,把 140 报成 520),它对投票的任何异议都无效 → 信投票。
            guard let vision = visionValue, visionMoving, abs(vision) <= jumpCap,
                  let score = visionHypothesisScore,
                  score <= options.visionHypothesisMaximumScore else {
                return gray
            }
            if (vision > 0) != (gray > 0) {
                // 方向相反:周期内容上“下移 x”和“上移 周期 − x”在行投影里
                // 一模一样,投票分不清方向;配准靠特征对应定方向,更可信。
                // (实测 240 步长撞上 482 周期的页面:配准说下移 240,投票说
                // 上移 228,信投票会整页倒着拼。)
                return vision
            }
            // 同向量级不一致:出错的那一路只会把位移报成“真位移 ± 周期”,
            // 真位移是两者中较小的那个——记录在案的同向分歧(含回归用例:
            // 配准 385/420/520 对投票 135/150/140,投票 604 对配准 180)
            // 无一例外。取较小者,两路谁对就采信谁。
            return abs(vision) < abs(gray) ? vision : gray
        }

        // ② 投票无重叠:配准单独立场需过假设施加验证
        if let vision = visionValue {
            if !visionMoving { return 0 }
            if let score = visionHypothesisScore,
               score <= options.visionHypothesisMaximumScore,
               abs(vision) <= jumpCap {
                return vision
            }
        }
        return nil
    }
}
