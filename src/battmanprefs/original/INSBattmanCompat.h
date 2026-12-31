#import <UIKit/UIKit.h>
#include <string.h>

#define _(text) INSBattmanLocalized(text)

static inline NSString *INSBattmanLocalized(const char *text) {
    if (!text) return @"";
    if (strcmp(text, "Brightness Slider") == 0) return @"亮度滑块";
    if (strcmp(text, "Brightness Limits (nits)") == 0) return @"亮度限制 (nits)";
    if (strcmp(text, "Slider Max") == 0) return @"滑块最大值";
    if (strcmp(text, "Present") == 0) return @"当前";
    if (strcmp(text, "Physical") == 0) return @"实际亮度";
    if (strcmp(text, "Min (Dimming)") == 0) return @"最低值（调暗）";
    if (strcmp(text, "Dimming") == 0) return @"调暗";
    return [NSString stringWithUTF8String:text];
}

@interface CALayer (INSBattmanSmoothCorners)
- (void)setSmoothCorners:(BOOL)enabled;
@end

@interface UIColor (INSBattmanCompat)
+ (UIColor *)compatBlueColor;
+ (UIColor *)compatGreenColor;
+ (UIColor *)compatGrayColor;
+ (UIColor *)compatGray4Color;
+ (UIColor *)compatLabelColor;
+ (UIColor *)compatSecondaryLabelColor;
+ (UIColor *)compatSeparatorColor;
+ (UIColor *)tertiaryCompatFillColor;
@end
