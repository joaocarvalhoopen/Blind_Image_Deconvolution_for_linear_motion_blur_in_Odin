// Blind Image Deconvolution for linear motion blur in Odin
//
// Description:
// This is a blind image deconvolution but because bling deconvolutions are hill
// posed mathematical problems all there good and generic solutions have a very
// complex implementation. It's a inverse mathematical problem.
// I have been told that one of the best blind deconvolution softwares is one from
// ZEISS, but in here, we are doing something very simple.
// For this we introduce a prior to the problem, that is a constrain. That the
// motion in the motion blur is Linear ( a line ) with some length and a direction.
// And for this simplified case we can use a blind heuristic kernel deconvolution,
// determined automatically from the motion blur image.
// 
// 
// Linear Motion Blur, we can be very effective by exploiting two statistical
// properties of natural images:
//
//   - Angle Detection ( The "Smoothest" Direction ) : Motion blur acts like a "smear."
//                                                     If you look along the direction
//          of the blur, the pixel variance ( difference between neighbors ) is minimized.
//          We can check angles from 0° to 180° to find which one has the lowest Total Variation.
//          We will use derivatives with bicubic upscalling to increase the percision.
//
//   - Length Detection ( The "Ghost" Signature ) : The derivative of a motion blur kernel
//                                                  is a positive spike at the start
//          and a negative spike at the end. If we look at the autocorrelation of the image
//          gradients along the detected angle, we will find a strong negative peak at the
//          distance corresponding to the blur length.
//
// The deconvolution uses the iterative method of Richardson Lucy.
// All the calculations are made in f64, because in blind deconvolution small errors compound. 
// 
// License :
//    MIT Open Source license 
// 

package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import stbi "vendor:stb/image"

Image_FP :: struct {
    
    width    : int,
    height   : int,
    channels : int,
    data     : [ ]f64
}

Kernel :: struct {
    
    size : int,
    data : [ ]f64
}

load_image_as_fp :: proc ( filename : string ) -> 
                         ( img : Image_FP,
                           ok  : bool ) {
    
    c_str := strings.clone_to_cstring( filename )
    defer delete( c_str )

    x : i32
    y : i32
    n : i32
    data := stbi.load( c_str, & x, & y, & n, 3 )
    
    if data == nil {
        
        return Image_FP{}, false
    }
    defer stbi.image_free( data )

    img.width    = int( x )
    img.height   = int( y )
    img.channels = 3
    count       := img.width * img.height * img.channels
    img.data = make( [ ]f64, count )

    for i in 0 ..< count {
        
        img.data[ i ] = f64( data[ i ] ) / 255.0
    }

    return img, true
}

save_ppm :: proc ( filename : string,
                   img      : Image_FP ) {
    
    f, err := os.open( filename, os.O_WRONLY | os.O_CREATE | os.O_TRUNC, 0o644 )
    if err != os.ERROR_NONE {
        
        fmt.printfln( "Error opening file for write: %s", filename )
        return
    }
    defer os.close( f )

    header := fmt.tprintf( "P6\n%d %d\n255\n", img.width, img.height )
    os.write_string( f, header )

    pixel_data := make( [ ]u8, len( img.data ) )
    defer delete( pixel_data )

    for i in 0 ..< len( img.data ) {
        
        val := img.data[ i ] * 255.0
        if val < 0.0 {
           
            val = 0.0
        }
        if val > 255.0 {
           
            val = 255.0
        }
        pixel_data[ i ] = u8( val )
    }

    os.write( f, pixel_data )
    fmt.printfln( "Saved : %s", filename )
}

create_empty_image :: proc ( w : int,
                             h : int,
                             c : int ) -> 
                             Image_FP {
    
    return Image_FP{
        
        width    = w,
        height   = h,
        channels = c,
        data     = make( []f64, w * h * c )
    }
}

destroy_image :: proc ( img : ^Image_FP ) {
    
    delete( img.data )
}

// Gets the grayscale value using Bilinear Interpolation.
// This is crucial for accurate Angle and Length detection at sub-pixel levels.
get_gray_bilinear :: proc ( img : Image_FP,
                            x   : f64,
                            y   : f64 ) -> 
                            f64 {
    
    // 1. Floor to find top-left integer coordinate
    x0 := int( math.floor( x ) )
    y0 := int( math.floor( y ) )
    x1 := x0 + 1
    y1 := y0 + 1

    // Bounds check
    if x0 < 0 || x1 >= img.width || y0 < 0 || y1 >= img.height {
        
        return 0.0
    }

    // 2. Fetch gray at integer coord
    get_raw :: proc ( img : Image_FP,
                      ix  : int,
                      iy  : int ) -> 
                      f64 {
        
        idx := ( iy * img.width + ix ) * img.channels
        // RGB to Grayscale
        val := 0.299 * img.data[ idx ] + 0.587 * img.data[ idx + 1 ] + 0.114 * img.data[ idx + 2 ]
        return f64( val )
    }

    v00 := get_raw( img, x0, y0 )
    v10 := get_raw( img, x1, y0 )
    v01 := get_raw( img, x0, y1 )
    v11 := get_raw( img, x1, y1 )

    // 3. Calculate weights ( fractional parts )
    sx := x - f64( x0 )
    sy := y - f64( y0 )

    // 4. Interpolate
    // Top row
    top := v00 * ( 1.0 - sx ) + v10 * sx
    
    // Bottom row
    bot := v01 * ( 1.0 - sx ) + v11 * sx
    
    // Combine
    return top * ( 1.0 - sy ) + bot * sy
}

generate_motion_kernel :: proc ( length        : int,
                                 angle_degrees : f64 ) -> 
                                 Kernel {

    size := length
    if size % 2 == 0 { 
        
        size += 1 
    }
    
    k_data    := make( [ ]f64, size * size )
    center    := f64( size ) / 2.0
    
    angle_rad := angle_degrees * ( math.PI / 180.0 )
    cos_a     := math.cos( angle_rad )
    sin_a     := math.sin( angle_rad )
    
    // High precision rasterization for the kernel generation itself
    steps := length * 4 // Super-sampling
    sum   : f64 = 0.0
    
    for i in 0 ..< steps {
        t    := f64( i ) / f64( steps - 1 ) 
        dist := ( t - 0.5 ) * f64( length )
        
        x := center + dist * cos_a
        y := center + dist * sin_a
        
        ix := int( x )
        iy := int( y )
        
        if ix >= 0 && ix < size && iy >= 0 && iy < size {
            
            idx           := iy * size + ix
            k_data[ idx ] += 1.0 // Accumulate energy
        }
    }

    // Normalize
    for v in k_data { 
        
        sum += v
    }
    if sum > 0 {
        
        for i in 0 ..< len( k_data ) {
           
            k_data[ i ] /= sum
        }
    }

    return Kernel{
                size = size,
                data = k_data
            }
}

convolve :: proc ( img : Image_FP,
                   k   : Kernel ) -> 
                   Image_FP {
    
    result := create_empty_image( img.width, img.height, img.channels )
    half_k := k.size / 2
    
    for y in 0 ..< img.height {
        
        for x in 0 ..< img.width {
            
            for c in 0 ..< img.channels {
                
                sum : f64 = 0.0
                for ky in 0 ..< k.size {
                    
                    for kx in 0 ..< k.size {
                        
                        sample_x := x + ( kx - half_k )
                        sample_y := y + ( ky - half_k )
                        
                        if sample_x < 0 {
                           
                            sample_x = 0
                        }
                        if sample_x >= img.width { 
                            
                            sample_x = img.width - 1 
                        }
                        if sample_y < 0 { 
                            
                            sample_y = 0 
                        }
                        if sample_y >= img.height {
                           
                           sample_y = img.height - 1 
                        }
                        
                        pixel_val  := img.data[ ( sample_y * img.width + sample_x ) * img.channels + c ]
                        kernel_val := k.data[ ky * k.size + kx ]
                        sum        += pixel_val * kernel_val
                    }
                }
                result.data[ ( y * result.width + x ) * result.channels + c ] = sum
            }
        }
    }
    
    return result
}

richardson_lucy :: proc ( blurred    : Image_FP,
                          k          : Kernel,
                          iterations : int ) -> 
                          Image_FP {
    
    fmt.printfln( "Starting Restoration ( %d steps )...", iterations )
    estimate := create_empty_image( blurred.width, blurred.height, blurred.channels )
    copy( estimate.data, blurred.data )
    
    k_flipped := Kernel{ 
                    size = k.size,
                    data = make( [ ]f64, len( k.data ) )
                    }
    defer delete( k_flipped.data )
    for i in 0 ..< len( k.data ) {
       
        k_flipped.data[ i ] = k.data[ len( k.data ) - 1 - i ]
    }

    for i in 0 ..< iterations {
        
        fmt.printfln( "  Step %d / %d", i + 1, iterations )
        
        est_blurred := convolve( estimate, k )
        ratio := create_empty_image( blurred.width, blurred.height, blurred.channels )
        
        for p in 0 ..< len( ratio.data ) {
            
            div := est_blurred.data[ p ]
            if div < 0.0001 {
               
                div = 0.0001
            } 
            ratio.data[ p ] = blurred.data[ p ] / div
        }
        destroy_image( & est_blurred )
        
        error_factor := convolve( ratio, k_flipped )
        destroy_image( & ratio )
        
        for p in 0 ..< len( estimate.data ) {
            
            estimate.data[ p ] *= error_factor.data[ p ]
        }
        
        destroy_image( & error_factor )
    }
    
    fmt.println( "\nRestoration Complete." )
    return estimate
}

// Uses f64 Gradient Projection + Bilinear Interpolation
calculate_variation_f64 :: proc ( img       : Image_FP,
                                  angle_deg : f64 ) -> 
                                  f64 {
                                      
    rads  := angle_deg * ( math.PI / 180.0 )
    cos_a := math.cos( rads )
    sin_a := math.sin( rads )

    total_variance : f64 = 0.0
    count          := 0

    // Margin to allow bilinear sampling +1 pixel
    margin := 2
    for y in margin ..< img.height - margin {
        
        for x in margin ..< img.width - margin {
            
            fx := f64( x )
            fy := f64( y )

            // Calculate Gradients ( Central Difference ) using f64 precision
            // Gx = Right - Left
            gx := get_gray_bilinear( img, fx + 1.0, fy ) - get_gray_bilinear( img, fx - 1.0, fy )
            
            // Gy = Down - Up
            gy := get_gray_bilinear( img, fx, fy + 1.0 ) - get_gray_bilinear( img, fx, fy - 1.0 )

            // Project: | G . u |
            // This is the magnitude of the derivative in the direction of motion
            val := math.abs( gx * cos_a + gy * sin_a )
            
            total_variance += val
            count          += 1
        }
    }
    
    if count == 0 { 
        
        return 1e9
    }
    return total_variance / f64( count )
}

estimate_blur_length_f64 :: proc ( img       : Image_FP,
                                   angle_deg : f64 ) -> 
                                   int {
                                       
    rads := angle_deg * ( math.PI / 180.0 )
    dx   := math.cos( rads )
    dy   := math.sin( rads )
    
    max_search_len     := 100 
    lowest_correlation : f64 = 1e9
    best_len := 1

    // Optimization : Pre-calculate Gradients
    // We compute the gradient along the motion vector ONCE for every pixel
    // Then we auto-correlate this gradient map.
    gradient_map := make( [ ]f64, img.width * img.height )
    defer delete( gradient_map )

    for y in 0 ..< img.height {
        
        for x in 0 ..< img.width {
            
            fx := f64( x )
            fy := f64( y )
            
            // Calculate gradient strictly along the direction vector
            // val( 0 ) - val( -1 )
            p0 := get_gray_bilinear( img, fx, fy )
            pm := get_gray_bilinear( img, fx - dx, fy - dy )
            gradient_map[ y * img.width + x ] = p0 - pm
        }
    }

    // Now compute autocorrelation of the gradient map
    // We look for index K where correlation is most negative
    for k in 1 ..< max_search_len {
        
        sum_corr : f64 = 0.0
        count    := 0
        
        margin   := k + 2
        for y in margin ..< img.height - margin {
            
            for x in margin ..< img.width - margin {
                
                // Gradient at 0
                g0 := gradient_map[ y * img.width + x ]
                
                // We need to shift spatially by K along the vector
                // to sample the gradient at that physical location.
                
                fx_k := f64( x ) + f64( k ) * dx
                fy_k := f64( y ) + f64( k ) * dy
                
                // Re-sample the gradient map? No, Gradient map is discrete.
                // Better to use Bilinear fetch on Gradient Map?
                // For speed / simplicity, let's round indices for the correlation step,
                // but relying on the high-precision gradient calculation.
                
                kx := int( fx_k + 0.5 )
                ky := int( fy_k + 0.5 )
                
                if kx >= 0 && kx < img.width && ky >= 0 && ky < img.height {
                    
                    gk       := gradient_map[ ky * img.width + kx ]
                    sum_corr += ( g0 * gk )
                    count    += 1
                }
            }
        }

        if count > 0 {
            
            score := sum_corr / f64( count )
            if score < lowest_correlation {
                
                lowest_correlation = score
                best_len           = k
            }
        }
    }

    return best_len
}

compare_kernels :: proc ( k1 : Kernel,
                          k2 : Kernel ) {
                              
    fmt.println( "\n==> Kernel Comparison" )
        
    // Error Calculation ( MSE )
    // We assume kernels are centered. If sizes differ, we align centers.
    
    mse   : f64 = 0.0
    count := 0
    
    c1 := k1.size / 2
    c2 := k2.size / 2
    
    // Iterate over a virtual grid large enough for both
    max_radius := c1
    if c2 > c1 { 
        
        max_radius = c2
    }
    
    for dy in -max_radius ..= max_radius {
        
        for dx in -max_radius ..= max_radius {
            
            val1 : f64 = 0.0
            val2 : f64 = 0.0
            
            // Sample K1
            k1_y := c1 + dy
            k1_x := c1 + dx
            if k1_x >= 0 && k1_x < k1.size && k1_y >= 0 && k1_y < k1.size {
                
                val1 = k1.data[ k1_y * k1.size + k1_x ]
            }
            
            // Sample K2
            k2_y := c2 + dy
            k2_x := c2 + dx
            if k2_x >= 0 && k2_x < k2.size && k2_y >= 0 && k2_y < k2.size {
                
                val2 = k2.data[ k2_y * k2.size + k2_x ]
            }
            
            diff  := f64( val1 - val2 )
            mse   += diff * diff
            count += 1
        }
    }
    
    mse /= f64( count )
    fmt.printfln( "Mean Squared Error between kernels : %.9f", mse )
    
    if mse < 0.0001 {
        
        fmt.println( "Result : Excellent Match" )
    } else if mse < 0.001 {
        
        fmt.println( "Result : Good Match" )
    } else {
        
        fmt.println("Result : Divergent")
    }
}

blindlly_find_the_kernel :: proc ( blurred_img : Image_FP ) -> 
                                 ( Kernel,
                                   f64,
                                   int ) {
                                       
    fmt.println( "\n==> Starting High-Precision Blind Detection" )

    // Step 1 : Find the Angle using Multi-Pass Search
    best_angle   : f64 = 0.0
    min_variance : f64 = max( f64 )
    
    // Pass 1 : Coarse ( 0 to 180, step 5.0 )
    for a := 0; a < 180; a += 5 {
        
        v := calculate_variation_f64( blurred_img, f64( a ) )
        if v < min_variance {
            
            min_variance = v
            best_angle = f64( a )
        }
    }
    
    fmt.printfln( "Pass 1 ( Coarse ) Best: %.2f degrees ", best_angle )
    
    // Pass 2 : Fine ( Best +/- 5.0, step 0.5 )
    start_a := best_angle - 5.0
    end_a   := best_angle + 5.0
    for a := start_a; a <= end_a; a += 0.5 {
        
        v := calculate_variation_f64( blurred_img, a )
        if v < min_variance {
            
            min_variance = v
            best_angle   = a
        }
    }
    
    fmt.printfln( "Pass 2 ( Fine )   Best: %.2f degrees", best_angle )

    // Pass 3: Ultra-Fine ( Best +/- 0.5, step 0.05 )
    start_a = best_angle - 0.5
    end_a   = best_angle + 0.5
    for a := start_a; a <= end_a; a += 0.05 {
        
        v := calculate_variation_f64( blurred_img, a )
        if v < min_variance {
            
            min_variance = v
            best_angle   = a
        }
    }
    fmt.printfln( "Pass 3 ( Micro )  Best: %.2f degrees", best_angle )

    // Step 2 : Find the Length
    len := estimate_blur_length_f64( blurred_img, best_angle )
    
    fmt.printfln( "Estimated Angle  : %.4f degrees", best_angle )
    fmt.printfln( "Estimated Length : %d pixels\n", len )

    return generate_motion_kernel( len, f64( best_angle ) ), best_angle, len
}

main :: proc ( ) {
    
    // 1. Set the parameters
    input_file  := "./input_images/books.png"
    blur_length := 55     // Motion blur linear ( line ) length in pixels.       
    blur_angle  := 45.0   // Direction angle of the linear ( line ) blur.  
    
    // Number of steps in the iterative deconvolution.
    rl_iterations := 25 // 18 // 10 // 15       

    fmt.printfln( "\n\nBegin Blind Deconvolution for Linear Motion Blur in Odin...\n\n" )
    fmt.printfln( "True parameters:" )
    fmt.printfln( "  Length : %d pixels", blur_length )
    fmt.printfln( "  Angle  : %.4f degrees\n", blur_angle )

    // 2. Load Image
    original, ok := load_image_as_fp( input_file )
    if !ok {
       
        return
    }
    defer destroy_image( & original )
    save_ppm( "1_original.ppm", original )

    // 3. Generate Ground Truth Kernel
    true_kernel := generate_motion_kernel( blur_length, blur_angle )
    defer delete( true_kernel.data )

    // 4. Apply Blur
    fmt.println( "\nApplying Motion Blur...\n" )
    blurred := convolve( original, true_kernel )
    defer destroy_image( & blurred )
    save_ppm( "2_motion_blur.ppm", blurred )

    // 5. Blind Deconvolution
    found_kernel, found_angle, found_len := blindlly_find_the_kernel( blurred )
    defer delete( found_kernel.data )

    // 6. Analysis
    compare_kernels( true_kernel, found_kernel )
    
    err_ang := math.abs( blur_angle - found_angle )
    err_len := math.abs( blur_length - found_len )
    
    fmt.printfln( "\nParameter Error:" )
    fmt.printfln( "  Length Error : %d pixels", err_len )
    fmt.printfln( "  Angle Error  : %.4f degrees\n", err_ang )
    
    // 7. Restoration
    blind_restored := richardson_lucy( blurred, found_kernel, rl_iterations )
    defer destroy_image( & blind_restored )
    save_ppm( "3_blind_heuristic_restored.ppm", blind_restored )

    fmt.printfln( "\n\n...end Blind Deconvolution for Linear Motion Blur in Odin.\n\n" )
}
