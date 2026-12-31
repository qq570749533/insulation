// insulation-extras | PSViewController 最小声明（原版 Hello 120Hz 的面板入口继承它）
#import <UIKit/UIKit.h>

@interface PSViewController : UIViewController
@property (nonatomic, retain) id specifier;
- (id)initForContentSize:(CGSize)size;
@end
