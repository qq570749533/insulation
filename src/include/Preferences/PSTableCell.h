// insulation-extras | PSTableCell 最小声明（面板只把它当 UITableViewCell 用）
#import <UIKit/UIKit.h>
#import "PSSpecifier.h"

@interface PSTableCell : UITableViewCell
@property (nonatomic, retain) PSSpecifier *specifier;
@end
