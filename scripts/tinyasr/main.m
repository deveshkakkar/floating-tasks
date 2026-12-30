#import <UIKit/UIKit.h>
#import <sys/resource.h>
#import "tinyasr.h"

static double clockSeconds(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSString *asset(NSString *name) { return [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:name]; }

static NSDictionary *run(tinyasr_models *model, NSString *name, BOOL paced, NSData *pcm) {
    NSCAssert(pcm.length > 0, @"Missing fixture");
    char err[512] = {};
    tinyasr_session *session = tinyasr_session_new(model, "en", NULL, 4, 0, err, sizeof err);
    if (!session) return @{@"error": @(err)};
    tinyasr_session_set_context(session, "Raspberry Pi, TestFlight, Floating Brain", NULL, NULL, 0);
    NSMutableArray *words = [NSMutableArray array];
    size_t samples = pcm.length / sizeof(float), step = 1600;
    double first = -1, start = clockSeconds(), finish = 0;
    for (size_t i = 0;; i += step) {
        BOOL final = i >= samples;
        double wait = start + MIN(i+step, samples)/16000.0 - clockSeconds();
        if (paced && !final && wait > 0) [NSThread sleepForTimeInterval:wait];
        if (final) finish = clockSeconds();
        const char *json = final ? tinyasr_session_finish(session) :
            tinyasr_session_push(session, (const float *)pcm.bytes + i, MIN(step, samples-i));
        if (json) {
            NSData *data = [NSData dataWithBytes:json length:strlen(json)];
            for (NSDictionary *event in [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) {
                if (!final && first < 0 && ([event[@"open"] count] || [event[@"tail"] count] || [event[@"words"] count]))
                    first = clockSeconds()-start;
                if ([event[@"type"] isEqual:@"replace"]) [words removeAllObjects];
                if ([event[@"type"] isEqual:@"commit"] || [event[@"type"] isEqual:@"replace"])
                    for (NSDictionary *word in event[@"words"]) [words addObject:word[@"text"]];
            }
        }
        if (final) break;
    }
    double end = clockSeconds();
    tinyasr_session_free(session);
    return @{@"clip":name, @"seconds":@(samples/16000.0), @"firstWallSeconds":@(first), @"paced":@(paced),
             @"elapsedMs":@((end-start)*1000), @"finishMs":@((end-finish)*1000),
             @"text":[words componentsJoinedByString:@" "]};
}

static NSDictionary *benchmark(void) {
    char err[512] = {};
    double start = clockSeconds();
    tinyasr_models *model = tinyasr_load_file(asset(@"english.tzf").fileSystemRepresentation,
                                              asset(@"silero.onnx").fileSystemRepresentation, err, sizeof err);
    if (!model) return @{@"error":@(err)};
    double load = clockSeconds()-start;
    tinyasr_set_threads(model, 2);
    NSMutableArray *clips = [NSMutableArray array];
    for (int pass = 0; pass < 4; pass++)
        for (int i = 1; i <= 4; i++) @autoreleasepool {
            [clips addObject:run(model, [NSString stringWithFormat:@"%d.pcm",i],pass == 3, [NSData dataWithContentsOfFile:asset([NSString stringWithFormat:@"%d.pcm",i])])];
        }
    struct rusage usage = {};
    getrusage(RUSAGE_SELF, &usage);
    tinyasr_free(model);
    return @{@"loadMs":@(1000*load), @"peakRSS":@(usage.ru_maxrss), @"clips":clips};
}

#import <AVFoundation/AVFoundation.h>
@interface Demo : UIResponder <UIApplicationDelegate,AVAudioRecorderDelegate>
@property(nonatomic,strong) UIWindow *window;
@property(nonatomic,strong) UIButton *button;
@property(nonatomic,strong) UITextView *view;
@property(nonatomic,strong) AVAudioRecorder *recorder;
@property(nonatomic,assign) tinyasr_models *model;
@end
@implementation Demo
- (NSURL *)clip { return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"voice.wav"]]; }
- (void)ready:(NSString *)text {
    self.view.text = text;
    self.button.enabled = YES;
    [self.button setTitle:@"Record" forState:UIControlStateNormal];
}
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    [[NSFileManager defaultManager] removeItemAtURL:self.clip error:nil];
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = [UIColor colorWithRed:.07 green:.085 blue:.16 alpha:1];
    self.view = [UITextView new];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.textColor = UIColor.whiteColor;
    self.view.editable = NO;
    self.view.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
    self.view.text = @"Loading TinyASR…";
    self.button = [UIButton buttonWithType:UIButtonTypeSystem];
    self.button.configuration = [UIButtonConfiguration filledButtonConfiguration];
    self.button.tintColor = UIColor.systemIndigoColor;
    self.button.enabled = NO;
    [self.button addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.text = @"TinyASR   /   English\nOn this iPhone only · 45 seconds max";
    label.textColor = UIColor.systemMintColor;
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label,self.view,self.button]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 20;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [controller.view addSubview:stack];
    UILayoutGuide *guide = controller.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:guide.topAnchor constant:28],
        [stack.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-30],
        [stack.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-24],
        [self.button.heightAnchor constraintEqualToConstant:64]]];
    self.window.rootViewController = controller;
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        if ([NSProcessInfo.processInfo.arguments containsObject:@"--benchmark"]) {
            NSData *data = [NSJSONSerialization dataWithJSONObject:benchmark() options:0 error:nil];
            [data writeToFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/hints.json"] atomically:YES];
        }
        char err[512] = {};
        self.model = tinyasr_load_file(asset(@"english.tzf").fileSystemRepresentation,
                                       asset(@"silero.onnx").fileSystemRepresentation, err, sizeof err);
        if (self.model) tinyasr_set_threads(self.model,2);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.model) [self ready:@"Tap Record, speak your thought, then tap Stop to see the transcript.\n\nAudio is deleted after transcription. Nothing is added to your tasks."];
            else self.view.text = @"Model unavailable.";
        });
    });
    return YES;
}
- (void)toggle {
    self.button.enabled = NO;
    if (self.recorder) { [self.recorder stop]; return; }
    [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL allowed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!allowed) { [self ready:@"Allow microphone access for VoiceTrial in Settings."]; return; }
            if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
                [self ready:@"Tap Record to start."]; return;
            }
            AVAudioSession *audio = AVAudioSession.sharedInstance;
            NSError *error = nil;
            NSDictionary *settings = @{AVFormatIDKey:@(kAudioFormatLinearPCM), AVSampleRateKey:@16000,
                AVNumberOfChannelsKey:@1, AVLinearPCMBitDepthKey:@16, AVLinearPCMIsFloatKey:@NO};
            if ([audio setCategory:AVAudioSessionCategoryRecord error:&error] && [audio setActive:YES error:&error])
                self.recorder = [[AVAudioRecorder alloc] initWithURL:self.clip settings:settings error:&error];
            self.recorder.delegate = self;
            if (![self.recorder recordForDuration:45]) {
                self.recorder = nil;
                [audio setActive:NO error:nil];
                [self ready:error.localizedDescription ?: @"Could not start. Try again."];
                return;
            }
            self.view.text = @"Listening…";
            [self.button setTitle:@"Stop and transcribe" forState:UIControlStateNormal];
            self.button.enabled = YES;
        });
    }];
}
- (void)applicationDidEnterBackground:(UIApplication *)app { [self.recorder stop]; }
- (void)audioRecorderDidFinishRecording:(AVAudioRecorder *)recorder successfully:(BOOL)ok {
    self.recorder = nil;
    [AVAudioSession.sharedInstance setActive:NO error:nil];
    self.view.text = @"Transcribing on this iPhone…";
    self.button.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:self.clip error:nil];
        AVAudioPCMBuffer *buffer = file.length > 0 ? [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:(AVAudioFrameCount)file.length] : nil;
        NSData *pcm = nil;
        if (ok && buffer && file.processingFormat.sampleRate == 16000 && [file readIntoBuffer:buffer error:nil])
            pcm = [NSData dataWithBytes:buffer.floatChannelData[0] length:buffer.frameLength*sizeof(float)];
        [[NSFileManager defaultManager] removeItemAtURL:self.clip error:nil];
        NSString *text = pcm.length ? run(self.model,@"voice",NO,pcm)[@"text"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{ [self ready:text.length ? text : @"No words detected. Try a longer note."]; });
    });
}
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc,argv,nil,NSStringFromClass(Demo.class)); }
}
