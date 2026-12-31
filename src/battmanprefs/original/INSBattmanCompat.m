#import "INSBattmanCompat.h"
#import <QuartzCore/QuartzCore.h>

@implementation UIColor (INSBattmanCompat)
+ (UIColor *)compatBlueColor { return UIColor.systemBlueColor; }
+ (UIColor *)compatGreenColor { return UIColor.systemGreenColor; }
+ (UIColor *)compatGrayColor { return UIColor.systemGrayColor; }
+ (UIColor *)compatGray4Color { return UIColor.systemGray4Color; }
+ (UIColor *)compatLabelColor { return UIColor.labelColor; }
+ (UIColor *)compatSecondaryLabelColor { return UIColor.secondaryLabelColor; }
+ (UIColor *)compatSeparatorColor { return UIColor.separatorColor; }
+ (UIColor *)tertiaryCompatFillColor { return UIColor.tertiarySystemFillColor; }
@end

@implementation CALayer (INSBattmanSmoothCorners)
- (void)setSmoothCorners:(BOOL)enabled {
    if (@available(iOS 13.0, *)) self.cornerCurve = enabled ? kCACornerCurveContinuous : kCACornerCurveCircular;
}
@end
